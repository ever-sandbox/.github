#!/usr/bin/env bash
# Leva os repositórios do Hermes de uma org para outra: cria o repo, copia branches e tags (sem
# force), recria as Releases e, com --trocar-refs, abre em cada repo o PR que troca as referências
# à org antiga. Complementa o scripts/bootstrap-enterprise.sh (que prepara a org) e cobre a
# seção 2 do roteiro (docs/migracao-enterprise.md).
#
# Uso:
#   scripts/migrar-repos.sh --org NOVA_ORG --from ORG_ANTIGA                    # simulação
#   scripts/migrar-repos.sh --org NOVA_ORG --from ORG_ANTIGA --apply            # cria e copia
#   scripts/migrar-repos.sh --org NOVA_ORG --from ORG_ANTIGA --trocar-refs --apply
#
# Opções:
#   --org NOME              org de destino (obrigatória)
#   --from NOME             org de origem, só lida (obrigatória)
#   --repo NOME             repositório a levar (repetível; padrão: os da plataforma)
#   --visibilidade V        internal (padrão), private ou public
#   --trocar-refs           abre em cada repo copiado o PR "chore: referências da org NOVA_ORG"
#   --apply                 executa; sem ela, só mostra o que faria
#
# Ordem sugerida: bootstrap-enterprise.sh --apply → migrar-repos.sh --apply → hermes setup org
# --apply (ruleset no lugar) → migrar-repos.sh --trocar-refs --apply → merge dos PRs.
#
# O que confere (aprendido no ensaio do hermes novo, 09/12/2026):
#   - repositório privado em org no plano Free não tem rulesets, fila de merge nem environments;
#   - o nome da imagem é <registry>/<ID do target> para a org inteira: dois repositórios com o
#     mesmo ID de target disputam o mesmo pacote (403 no push do segundo);
#   - overlay de prod sem digest (gerado pelo hermes novo até a v0.43.1) reprova com CFG011 no
#     primeiro PR que mexer no render de prod.
#
# Precisa de: gh autenticado como owner da org de destino (escopos admin:org, repo, workflow) e
# git. Idempotente: repo já copiado com os mesmos refs só mostra "ok". Nunca usa force.
set -euo pipefail

ORG=""
FROM=""
APPLY=false
TROCAR=false
VISIBILIDADE=internal
REPOS=()
PLATAFORMA=(hermes-engine .github hermes-portal hermes-docs hermes-politicas)
PENDENTES=()
ERROS=0

uso() {
  sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --org) ORG="${2:-}"; shift 2 ;;
    --from) FROM="${2:-}"; shift 2 ;;
    --repo) REPOS+=("${2:-}"); shift 2 ;;
    --visibilidade) VISIBILIDADE="${2:-}"; shift 2 ;;
    --trocar-refs) TROCAR=true; shift ;;
    --apply) APPLY=true; shift ;;
    -h|--help) uso 0 ;;
    *) echo "opção desconhecida: $1" >&2; uso 2 ;;
  esac
done

NOME_VALIDO='^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$'
for par in "org:$ORG" "from:$FROM"; do
  valor="${par#*:}"
  [ -n "$valor" ] || { echo "--${par%%:*} é obrigatória" >&2; uso 2; }
  [[ "$valor" =~ $NOME_VALIDO ]] || { echo "--${par%%:*} inválida: $valor" >&2; exit 2; }
done
[ "${ORG,,}" != "${FROM,,}" ] || { echo "--org e --from são a mesma org" >&2; exit 2; }
case "$VISIBILIDADE" in internal|private|public) ;; *) echo "--visibilidade inválida" >&2; exit 2 ;; esac
[ "${#REPOS[@]}" -gt 0 ] || REPOS=("${PLATAFORMA[@]}")
for r in "${REPOS[@]}"; do
  [[ "$r" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "repositório inválido: $r" >&2; exit 2; }
done
command -v gh >/dev/null || { echo "gh não encontrado" >&2; exit 2; }
command -v git >/dev/null || { echo "git não encontrado" >&2; exit 2; }
gh auth status >/dev/null 2>&1 || { echo "gh sem login: rode gh auth login" >&2; exit 2; }

titulo() { printf '\n== %s\n' "$*"; }
ok() { printf '  ok        %s\n' "$*"; }
info() { printf '  ·         %s\n' "$*"; }
aviso() { printf '  ⚠         %s\n' "$*"; }
pendente() { printf '  pendente  %s\n' "$*"; PENDENTES+=("$*"); }
erro() { printf '  ✗         %s\n' "$*" >&2; ERROS=$((ERROS + 1)); }
fazer() {
  local descricao="$1"
  shift
  if [ "$APPLY" = true ]; then
    if "$@" >/dev/null; then printf '  feito     %s\n' "$descricao"; else erro "falhou: $descricao"; fi
  else
    printf '  faria     %s\n' "$descricao"
  fi
}
existe() { gh api "$1" --silent >/dev/null 2>&1; }
ler() {
  local saida
  if saida="$(gh api "$1" --jq "$2" 2>/dev/null)"; then printf '%s' "$saida"; fi
}
# git com a credencial do gh (sem gravar token em disco nem na URL).
g() { git -c credential.helper= -c credential.helper='!gh auth git-credential' "$@"; }
url() { printf 'https://github.com/%s/%s.git' "$1" "$2"; }
refs() { g ls-remote --heads --tags "$(url "$1" "$2")" 2>/dev/null | grep -v '\^{}$' | sort || true; }

FROM_L="${FROM,,}"
ORG_L="${ORG,,}"
TRABALHO="$(mktemp -d)"
trap 'rm -rf "$TRABALHO"' EXIT

if [ "$APPLY" = true ]; then
  echo "Modo: APLICAR em $ORG (origem $FROM, só leitura)"
else
  echo "Modo: SIMULAÇÃO (nada muda). Para executar: --apply"
fi

# --- 1. org de destino ------------------------------------------------------------------------
titulo "1. Org $ORG"
if existe "orgs/$ORG"; then
  plano="$(ler "orgs/$ORG" '.plan.name // "desconhecido"')"
  ok "org existe (plano: ${plano:-sem permissão para ler})"
  if [ "$plano" = free ] && [ "$VISIBILIDADE" != public ]; then
    erro "plano Free: repositório $VISIBILIDADE fica sem rulesets, fila de merge e environments; use --visibilidade public ou suba o plano"
  fi
else
  if [ "$APPLY" = true ]; then
    echo "org $ORG não existe ou o gh não a enxerga" >&2
    exit 2
  fi
  aviso "org $ORG não existe ou o gh não a enxerga (simulação segue só com a origem)"
fi

# --- 2. repositórios --------------------------------------------------------------------------
titulo "2. Repositórios ($VISIBILIDADE)"
copiar() {
  local repo="$1" origem destino bare padrao
  origem="$(refs "$FROM" "$repo")"
  destino="$(refs "$ORG" "$repo")"
  if [ -n "$destino" ] && [ "$origem" = "$destino" ]; then
    ok "$repo: branches e tags iguais à origem"
    return 0
  fi
  if [ -n "$destino" ]; then
    # Repo com conteúdo diferente: só acrescenta o que falta (push sem force recusa divergência).
    aviso "$repo: destino já tem refs diferentes; o push sem force só acrescenta o que falta"
  fi
  info "$repo: $(grep -c refs/heads/ <<<"$origem" || true) branch(es), $(grep -c refs/tags/ <<<"$origem" || true) tag(s)"
  [ "$APPLY" = true ] || { printf '  faria     copiar branches e tags de %s/%s\n' "$FROM" "$repo"; return 0; }
  bare="$TRABALHO/$repo.git"
  g clone -q --bare "$(url "$FROM" "$repo")" "$bare"
  # Sem Actions durante a cópia: o push da branch padrão dispararia o CI (e a entrega).
  gh api -X PUT "repos/$ORG/$repo/actions/permissions" -F enabled=false --silent
  if g -C "$bare" push -q "$(url "$ORG" "$repo")" 'refs/heads/*:refs/heads/*' 'refs/tags/*:refs/tags/*'; then
    printf '  feito     %s: branches e tags copiados\n' "$repo"
  else
    erro "$repo: push recusado (divergência no destino?); nada foi forçado"
  fi
  padrao="$(ler "repos/$FROM/$repo" '.default_branch')"
  gh api -X PATCH "repos/$ORG/$repo" -f default_branch="${padrao:-main}" --silent || erro "$repo: branch padrão"
  gh api -X PUT "repos/$ORG/$repo/actions/permissions" -F enabled=true --silent
  if [ "$(refs "$FROM" "$repo" | grep refs/tags/)" = "$(refs "$ORG" "$repo" | grep refs/tags/)" ]; then
    ok "$repo: tags conferidas"
  else
    erro "$repo: tags diferentes depois da cópia"
  fi
}

releases() {
  local repo="$1" tag notas
  mapfile -t tags < <(ler "repos/$FROM/$repo/releases?per_page=100" '.[].tag_name' | tac)
  [ "${#tags[@]}" -gt 0 ] && [ -n "${tags[0]}" ] || return 0
  for tag in "${tags[@]}"; do
    if existe "repos/$ORG/$repo/releases/tags/$tag"; then continue; fi
    notas="$TRABALHO/notas.md"
    ler "repos/$FROM/$repo/releases/tags/$tag" '.body // ""' >"$notas"
    fazer "$repo: Release $tag" gh release create "$tag" -R "$ORG/$repo" --verify-tag \
      --title "$tag" --notes-file "$notas" --latest=false
  done
  info "$repo: marque a Release mais nova como latest (gh release edit <tag> -R $ORG/$repo --latest)"
}

for repo in "${REPOS[@]}"; do
  if ! existe "repos/$FROM/$repo"; then
    erro "$FROM/$repo não existe"
    continue
  fi
  if existe "repos/$ORG/$repo"; then
    ok "$ORG/$repo existe"
  else
    fazer "criar $ORG/$repo ($VISIBILIDADE, sem wiki, vazio)" gh api "orgs/$ORG/repos" \
      -f name="$repo" -f visibility="$VISIBILIDADE" -F has_wiki=false -F auto_init=false
  fi
  if [ "$APPLY" = true ] && ! existe "repos/$ORG/$repo"; then
    continue
  fi
  copiar "$repo"
  releases "$repo"
done

# --- 3. targets: IDs e overlays de produção -----------------------------------------------------
titulo "3. Targets (nome da imagem e overlays de prod)"
declare -A DONO=()
for repo in "${REPOS[@]}"; do
  padrao="$(ler "repos/$FROM/$repo" '.default_branch')"
  [ -n "$padrao" ] || continue
  mapfile -t arvore < <(ler "repos/$FROM/$repo/git/trees/$padrao?recursive=1" \
    '.tree[] | select(.type == "blob") | .path | select(startswith("infra/kubernetes/kustomize/"))')
  for caminho in "${arvore[@]}"; do
    [ -n "$caminho" ] || continue
    id="$(cut -d/ -f4 <<<"$caminho")"
    if [[ "$caminho" == */base/kustomization.yaml ]]; then
      if [ -n "${DONO[$id]:-}" ] && [ "${DONO[$id]}" != "$repo" ]; then
        pendente "target $id em ${DONO[$id]} e $repo: mesma imagem no registry; renomeie um ou dê a um deles a variable HERMES_REGISTRY com prefixo próprio"
      fi
      DONO[$id]="$repo"
      outro="$(ler "orgs/$ORG/packages/container/$id" '.repository.full_name // ""')"
      if [ -n "$outro" ] && [ "${outro,,}" != "${ORG,,}/${repo,,}" ]; then
        pendente "imagem $id já é pacote de $outro na org $ORG (403 no push de $repo)"
      fi
    fi
    if [[ "$caminho" == */overlays/prod/kustomization.yaml ]]; then
      if ! gh api -H "Accept: application/vnd.github.raw" "repos/$FROM/$repo/contents/$caminho?ref=$padrao" \
        2>/dev/null | grep -q 'digest:'; then
        pendente "$repo/$caminho sem digest: apague o overlay (a primeira promoção para prod o recria) ou o primeiro PR que mexer em prod reprova com CFG011"
      fi
    fi
  done
done
# Variables e secrets do repo não vão com os refs (os da org o bootstrap recria).
for repo in "${REPOS[@]}"; do
  for v in $(ler "repos/$FROM/$repo/actions/variables" '.variables[].name'); do
    valor="$(ler "repos/$FROM/$repo/actions/variables/$v" '.value')"
    pendente "$repo: recrie a variable $v (na origem: ${valor//$FROM_L/$ORG_L})"
  done
  for v in $(ler "repos/$FROM/$repo/actions/secrets" '.secrets[].name'); do
    pendente "$repo: recrie o secret $v (valor novo, nunca copiado)"
  done
done
[ "${#DONO[@]}" -gt 0 ] && info "${#DONO[@]} target(s) conferido(s)" || info "nenhum target nos repositórios pedidos"

# --- 4. referências à org antiga ----------------------------------------------------------------
titulo "4. Referências a $FROM"
trocar() {
  local repo="$1" dir="$TRABALHO/$repo" branch="chore/migracao-org-$ORG_L" arquivos restantes
  local fonte="$ORG"
  if ! existe "repos/$ORG/$repo"; then
    [ "$APPLY" = true ] && { info "$repo: ainda não está em $ORG"; return 0; }
    fonte="$FROM"   # simulação: mostra as trocas a partir da origem
  fi
  if [ -n "$(ler "repos/$ORG/$repo/pulls?head=$ORG:$branch&state=open" '.[0].html_url // ""')" ]; then
    ok "$repo: PR de referências já aberto"
    return 0
  fi
  rm -rf "$dir"
  g clone -q "$(url "$fonte" "$repo")" "$dir" 2>/dev/null || { erro "$repo: clone"; return 0; }
  # CHANGELOG e ADRs são histórico: ficam como estão.
  mapfile -t arquivos < <(git -C "$dir" grep -l -I -i -F "$FROM" -- . ':!CHANGELOG.md' ':!docs/adr/**' ':!**/package-lock.json' || true)
  if [ "${#arquivos[@]}" -eq 0 ] || [ -z "${arquivos[0]}" ]; then
    ok "$repo: sem referências a $FROM"
    return 0
  fi
  info "$repo: ${#arquivos[@]} arquivo(s) citam $FROM"
  [ "$TROCAR" = true ] || { pendente "$repo: referências a $FROM (use --trocar-refs)"; return 0; }
  for f in "${arquivos[@]}"; do
    # Repo (uses:, engine.repo, CODEOWNERS @org/time), aprovador org*time, registry e Pages.
    sed -i -e "s#ghcr\.io/$FROM_L#ghcr.io/$ORG_L#g" -e "s#$FROM_L\.github\.io#$ORG_L.github.io#g" \
      -e "s#$FROM/#$ORG/#g" -e "s#@$FROM\b#@$ORG#g" -e "s#$FROM\*#$ORG*#g" "$dir/$f"
  done
  restantes="$(git -C "$dir" grep -n -I -i -F "$FROM" -- . ':!CHANGELOG.md' ':!docs/adr/**' ':!**/package-lock.json' || true)"
  if [ -n "$restantes" ]; then
    pendente "$repo: $(wc -l <<<"$restantes") linha(s) ainda citam $FROM (nome de exibição, texto): revise no PR"
  fi
  if git -C "$dir" diff --quiet; then
    ok "$repo: nada a trocar automaticamente"
    return 0
  fi
  git -C "$dir" diff --stat | tail -1 | sed 's/^/  ·         /'
  [ "$APPLY" = true ] || { printf '  faria     %s: PR com as trocas\n' "$repo"; return 0; }
  git -C "$dir" switch -q -c "$branch"
  git -C "$dir" add -u
  git -C "$dir" -c user.name="$(gh api user --jq .login)" -c user.email="$(gh api user --jq '.id|tostring')+$(gh api user --jq .login)@users.noreply.github.com" \
    commit -q -m "chore: referências da org $ORG"
  g -C "$dir" push -q -u origin "$branch" || { erro "$repo: push da branch"; return 0; }
  fazer "$repo: PR de referências" gh pr create -R "$ORG/$repo" --head "$branch" \
    --title "chore: referências da org $ORG" \
    --body "Troca as referências a \`$FROM\` (callers, engine.repo, registry, CODEOWNERS, Pages) por \`$ORG\`. Gerado por \`scripts/migrar-repos.sh\`; CHANGELOG e ADRs ficam como histórico."
}
for repo in "${REPOS[@]}"; do
  trocar "$repo"
done

# --- 5. depois deste script -------------------------------------------------------------------
titulo "5. Passos seguintes (o script não faz)"
cat <<EOF
  1. hermes setup org $ORG --config hermes-org.yml (simulação) e --apply: rulesets, fila de merge,
     environments e variables. Com a fila de merge, enfileire os PRs com 'gh pr merge N' (sem
     --squash: o gh recusa a estratégia quando a fila define; e nunca --delete-branch).
  2. hermes-liquibase: gh workflow run hermes-liquibase.yml -R $ORG/hermes-engine --ref <tag>.
  3. Pacotes de produto não migram: o primeiro push na main de cada repo publica de novo.
  4. Argo CD: repoURL e registry para $ORG.
EOF

titulo "Resumo"
if [ "${#PENDENTES[@]}" -eq 0 ]; then
  echo "  nada pendente"
else
  echo "  ${#PENDENTES[@]} pendência(s):"
  printf '   - %s\n' "${PENDENTES[@]}"
fi
[ "$APPLY" = true ] || echo "  simulação: nada mudou. Rode com --apply para executar."
if [ "$ERROS" -gt 0 ]; then
  echo "  $ERROS erro(s)" >&2
  exit 1
fi
