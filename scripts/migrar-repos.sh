#!/usr/bin/env bash
# Leva os repositórios do Hermes (plataforma e produtos) de uma org para outra: confere o que não
# viaja, cria o repo, copia branches e tags (sem force), recria as Releases, copia as imagens
# implantadas (--copiar-imagens) e, com --trocar-refs, abre em cada repo o PR que troca as
# referências à org antiga, fixa a versão do engine e aponta os overlays para o registry novo.
#
# Repositório que já existe no destino com trabalho próprio (ex.: o .github de uma org que já
# está em uso) entra no modo mesclar: nenhum push de branch ou tag, nenhuma troca de branch
# padrão, de Actions ou de configuração, nenhuma Release. Só um PR (hermes/adocao) com os arquivos
# da origem que faltam no destino, já com as referências da org nova; arquivo que existe com outro
# conteúdo nunca é sobrescrito: vira conflito no PR e nas pendências.
# Complementa o scripts/bootstrap-enterprise.sh (que prepara a org) e cobre a seção 2 do roteiro
# (docs/migracao-enterprise.md).
#
# Uso:
#   scripts/migrar-repos.sh --org NOVA_ORG --from ORG_ANTIGA --todos             # simulação
#   scripts/migrar-repos.sh --org NOVA_ORG --from ORG_ANTIGA --todos --copiar-imagens --apply
#   scripts/migrar-repos.sh --org NOVA_ORG --from ORG_ANTIGA --todos --trocar-refs --apply
#
# Opções:
#   --org NOME              org de destino (obrigatória)
#   --from NOME             org de origem, só lida (obrigatória)
#   --todos                 todos os repositórios não arquivados da origem (plataforma e produtos)
#   --repo NOME             repositório a levar (repetível; padrão: os da plataforma)
#   --visibilidade V        internal (padrão), private ou public
#   --engine-ref REF        versão do engine nos repos copiados (padrão: a tag hermes/v* mais nova
#                           do hermes-engine da origem)
#   --registry R            registry da org nova (padrão: ghcr.io/<org de destino em minúsculas>)
#   --copiar-imagens        copia os digests implantados (overlays dev/homolog/prod, aplicação e
#                           -banco) e a imagem_base do Liquibase para o registry novo, mesmo digest
#   --trocar-refs           abre em cada repo copiado o PR "chore: referências da org NOVA_ORG"
#   --apply                 executa; sem ela, só mostra o que faria (nada é escrito)
#
# Ordem sugerida: congelar a origem (sem merge) → migrar-repos.sh (simulação: leia as pendências)
# → bootstrap-enterprise.sh --apply → migrar-repos.sh --todos --copiar-imagens --apply → hermes
# setup org --apply (ruleset no lugar) → migrar-repos.sh --todos --trocar-refs --apply → merge
# dos PRs (plataforma primeiro).
#
# O que confere (aprendido no ensaio do hermes novo, 09/12/2026):
#   - repositório privado em org no plano Free não tem rulesets, fila de merge nem environments;
#   - desde o engine v0.44.0 a imagem é <registry>/<repositório>/<ID do target>; o PR de
#     referências mantém o name que a base usa e grava a imagem nova em newName (ADR 0039), como
#     a promoção do engine faz;
#   - antes da v0.43.4 o engine é instalado por git+https anônimo e quebra com engine privado;
#   - overlay de prod sem digest (gerado pelo hermes novo até a v0.43.1) reprova com CFG011 no
#     primeiro PR que mexer no render de prod;
#   - assinaturas e atestações (cosign) estão presas à identidade da org antiga: não são copiadas.
#
# Precisa de: gh autenticado como owner da org de destino (escopos admin:org, repo, workflow) e
# git; com --copiar-imagens, crane, oras, docker buildx ou skopeo, com login nos dois registries.
# Idempotente: o que já está no destino só mostra "ok". Nunca usa force.
#
# Situação de cada repositório no destino (seção 4 mostra):
#   ausente      não existe: cria e copia branches, tags e Releases
#   vazio        existe sem nenhum commit: copia
#   copia-nossa  todos os commits do destino vieram da origem (cópia anterior): completa a cópia
#   existente    tem commits que não vieram da origem: modo mesclar (PR, nada sobrescrito)
set -euo pipefail

ORG=""
FROM=""
APPLY=false
TROCAR=false
TODOS=false
COPIAR_IMAGENS=false
ENGINE_REF=""
NEWREG=""
VISIBILIDADE=internal
REPOS=()
PLATAFORMA=(hermes-engine .github hermes-portal hermes-docs hermes-politicas)
PENDENTES=()
ERROS=0
REF_RE='^hermes/v[0-9]+\.[0-9]+\.[0-9]+(-rc\.[0-9]+)?$'
RAMO_ADOCAO=hermes/adocao
# Só para os testes (repositórios locais): de onde o git clona. O gh continua o de verdade.
GIT_BASE="${MIGRAR_GIT_BASE:-https://github.com}"

uso() {
  awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
  exit "${1:-0}"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --org) ORG="${2:-}"; shift 2 ;;
    --from) FROM="${2:-}"; shift 2 ;;
    --repo) REPOS+=("${2:-}"); shift 2 ;;
    --todos) TODOS=true; shift ;;
    --visibilidade) VISIBILIDADE="${2:-}"; shift 2 ;;
    --engine-ref) ENGINE_REF="${2:-}"; shift 2 ;;
    --registry) NEWREG="${2:-}"; shift 2 ;;
    --copiar-imagens) COPIAR_IMAGENS=true; shift ;;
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
if [ "$TODOS" = true ] && [ "${#REPOS[@]}" -gt 0 ]; then
  echo "use --todos ou --repo, não os dois" >&2
  exit 2
fi
for r in "${REPOS[@]}"; do
  [[ "$r" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "repositório inválido: $r" >&2; exit 2; }
done
if [ -n "$ENGINE_REF" ] && ! [[ "$ENGINE_REF" =~ $REF_RE ]]; then
  echo "--engine-ref fora do padrão hermes/vX.Y.Z[-rc.N]: $ENGINE_REF" >&2
  exit 2
fi
if [ -n "$NEWREG" ] && ! [[ "$NEWREG" =~ ^[a-z0-9.:-]+(/[a-z0-9._-]+)*$ ]]; then
  echo "--registry inválido (minúsculas, sem barra no fim): $NEWREG" >&2
  exit 2
fi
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
  # Com quebra de linha no fim: o read do último item não se perde.
  if saida="$(gh api "$1" --jq "$2" 2>/dev/null)" && [ -n "$saida" ]; then printf '%s\n' "$saida"; fi
}
# Conteúdo bruto de um arquivo do repo (vazio se não existe).
arquivo() { gh api -H "Accept: application/vnd.github.raw" "repos/$1/contents/$2?ref=$3" 2>/dev/null || true; }
# git com a credencial do gh (sem gravar token em disco nem na URL).
g() { git -c credential.helper= -c credential.helper='!gh auth git-credential' "$@"; }
url() { printf '%s/%s/%s.git' "$GIT_BASE" "$1" "$2"; }
refs() { g ls-remote --heads --tags "$(url "$1" "$2")" 2>/dev/null | grep -v '\^{}$' | LC_ALL=C sort || true; }
# Autor dos commits dos PRs: quem roda o script (e-mail noreply do GitHub).
autor_git() {
  local login id
  login="$(gh api user --jq .login)"
  id="$(gh api user --jq '.id|tostring')"
  printf '%s\n%s+%s@users.noreply.github.com\n' "$login" "$id" "$login"
}
plataforma() {
  local p
  for p in "${PLATAFORMA[@]}"; do [ "$p" = "$1" ] && return 0; done
  return 1
}
# a < b (versões hermes/vX.Y.Z)?
menor() {
  local a="${1#hermes/v}" b="${2#hermes/v}"
  [ "$a" != "$b" ] && [ "$(printf '%s\n%s\n' "$a" "$b" | sort -V | head -1)" = "$a" ]
}
# engine.ref de um hermes.yml/hermes-org.yml (bloco ou inline).
ref_config() {
  awk '
    /^engine:[ \t]*\{/ { if (match($0, /ref:[ \t]*["'\'']?hermes\/v[0-9.]+(-rc\.[0-9]+)?/)) {
        s = substr($0, RSTART, RLENGTH); sub(/^ref:[ \t]*["'\'']?/, "", s); print s; exit } }
    /^engine:/ { bloco = 1; next }
    bloco && /^[^ \t#]/ { bloco = 0 }
    bloco && /^[ \t]+ref:/ { s = $0; sub(/^[ \t]+ref:[ \t]*["'\'']?/, "", s); sub(/["'\'' \t#].*$/, "", s); print s; exit }
  '
}

# Lê (listar) ou reescreve (reescrever) as entradas images: de um kustomization de overlay.
# O name (o que a base usa) fica; a imagem nova vai em newName, como o with_image_digest do
# engine (ADR 0039): newName logo depois do name, e sem newName se a imagem nova for o name.
# listar: papel|name|newName|digest|imagem nova (só entradas com digest; | e não TAB, que o read
# junta quando o campo está vazio).
# shellcheck disable=SC2016 # programa awk: os $ são do awk
OVERLAY_AWK='
function papel(img,   n, p, ultimo) {
  n = split(img, p, "/"); ultimo = p[n]
  if (ultimo == alvo "-banco") return "banco"
  if (ultimo == alvo) return "app"
  if (length(ultimo) > length(alvo) + 1 && substr(ultimo, length(ultimo) - length(alvo)) == "-" alvo) return "app"
  return "outro"
}
function valor(linha,   s) {
  s = linha; sub(/^[ \t]*(- )?[ \t]*[A-Za-z]+:[ \t]*/, "", s); sub(/[ \t]+#.*$/, "", s)
  gsub(/["\047]/, "", s); return s
}
function chave(linha,   s) {
  s = linha; sub(/^[ \t]*(- )?[ \t]*/, "", s); if (s !~ /^[A-Za-z]+:/) return ""
  sub(/:.*/, "", s); return s
}
function fechar(   i, nome, novo_nome, dig, lnome, lnovo, recuo, p, nova, c) {
  if (n == 0) return
  nome = ""; novo_nome = ""; dig = ""; lnome = 0; lnovo = 0
  recuo = e[1]; sub(/-.*/, "", recuo); recuo = recuo "  "
  for (i = 1; i <= n; i++) {
    c = chave(e[i])
    if (c == "name") { nome = valor(e[i]); lnome = i }
    else if (c == "newName") { novo_nome = valor(e[i]); lnovo = i }
    else if (c == "digest") { dig = valor(e[i]) }
  }
  p = (dig == "") ? "" : papel(novo_nome != "" ? novo_nome : nome)
  if (p == "outro" && nome != "") p = papel(nome)
  nova = (p == "app") ? novo_app : (p == "banco") ? novo_banco : ""
  if (modo == "listar") {
    if (dig != "") printf "%s|%s|%s|%s|%s\n", p, nome, novo_nome, dig, nova
  } else {
    for (i = 1; i <= n; i++) {
      if (nova != "" && i == lnovo) {
        if (nova != nome) { s = e[i]; sub(/newName:.*/, "newName: " nova, s); print s }
        continue
      }
      print e[i]
      if (nova != "" && i == lnome && lnovo == 0 && nova != nome) print recuo "newName: " nova
    }
  }
  n = 0
}
/^images:[ \t]*$/ { if (modo != "listar") print; dentro = 1; n = 0; next }
dentro && /^[^ \t#-]/ { fechar(); dentro = 0 }
dentro && /^[ \t]*- / { fechar(); n = 1; e[1] = $0; next }
dentro && n > 0 && /^[ \t]+[^ \t]/ { e[++n] = $0; next }
dentro { fechar(); if (modo != "listar") print; next }
{ if (modo != "listar") print }
END { if (dentro) fechar() }
'
overlay() { awk -v modo="$1" -v alvo="$2" -v novo_app="$3" -v novo_banco="$4" "$OVERLAY_AWK"; }

# Histórico fica como está: CHANGELOG, ADRs, candidatas, hotfixes. Os manifests do Kustomize são
# tratados à parte (a base e o banco.yaml mantêm o nome antigo como chave, ADR 0039).
EXCLUIR=(':!CHANGELOG.md' ':!docs/adr/**' ':!**/package-lock.json' ':!infra/kubernetes/kustomize/**'
  ':!infra/releases/**' ':!.hermes/**')
# Em DIR (clone de REPO, árvore de trabalho): troca as referências a FROM, fixa a versão do engine e
# aponta os overlays para o registry novo. Usada pelo PR de referências (seção 7) e pelo modo
# mesclar (seção 4). Deixa em SUB_ARQUIVOS, SUB_PINS e SUB_OVERLAYS quantos arquivos mudaram.
SUB_ARQUIVOS=0
SUB_PINS=0
SUB_OVERLAYS=0
substituir() {
  local dir="$1" repo="$2" arquivos f id novo_app origem_f antes antiga oldreg_re
  SUB_PINS=0
  SUB_OVERLAYS=0
  # a. org e registry.
  mapfile -t arquivos < <(git -C "$dir" grep -l -I -i -F "$FROM" -- . "${EXCLUIR[@]}" || true)
  SUB_ARQUIVOS=0
  oldreg_re="${OLDREG//./\\.}"
  for f in "${arquivos[@]}"; do
    [ -n "$f" ] || continue
    SUB_ARQUIVOS=$((SUB_ARQUIVOS + 1))
    # Repo (uses:, engine.repo, CODEOWNERS @org/time), aprovador org*time, registry e Pages.
    sed -i -e "s#$oldreg_re#$NEWREG#g" -e "s#ghcr\.io/$FROM_L#$NEWREG#g" \
      -e "s#$FROM_L\.github\.io#$ORG_L.github.io#g" \
      -e "s#$FROM/#$ORG/#g" -e "s#@$FROM\b#@$ORG#g" -e "s#$FROM\*#$ORG*#g" "$dir/$f"
  done

  # b. versão do engine: uses + engine-ref dos callers, engine.ref do hermes.yml/hermes-org.yml
  # e o uvx do Makefile (o engine não se fixa a si mesmo).
  if [ "$repo" != hermes-engine ]; then
    for f in "$dir"/.github/workflows/*.yml "$dir"/.github/workflows/*.yaml; do
      [ -f "$f" ] || continue
      grep -qiE "uses:[ \t]*[\"']?$ORG/hermes-engine/\.github/workflows/[^@ ]+@hermes/v" "$f" || continue
      sed -i -E -e "s#(uses:[ \t]*[\"']?$ORG/hermes-engine/\.github/workflows/[^@[:space:]\"']+@)hermes/v[0-9]+\.[0-9]+\.[0-9]+(-rc\.[0-9]+)?#\1$ENGINE_REF#I" \
        -e "s#^([ \t]*engine-ref:[ \t]*[\"']?)hermes/v[0-9]+\.[0-9]+\.[0-9]+(-rc\.[0-9]+)?#\1$ENGINE_REF#" "$f"
    done
    for f in hermes.yml hermes-org.yml; do
      [ -f "$dir/$f" ] || continue
      sed -i -E -e "/^engine:/,/^[^ \t#]/ s#^([ \t]+ref:[ \t]*[\"']?)hermes/v[0-9]+\.[0-9]+\.[0-9]+(-rc\.[0-9]+)?#\1$ENGINE_REF#" \
        -e "/^engine:[ \t]*\{/ s#(ref:[ \t]*[\"']?)hermes/v[0-9]+\.[0-9]+\.[0-9]+(-rc\.[0-9]+)?#\1$ENGINE_REF#" "$dir/$f"
    done
    [ ! -f "$dir/Makefile" ] || sed -i -E "s#(/hermes-engine@)hermes/v[0-9]+\.[0-9]+\.[0-9]+(-rc\.[0-9]+)?#\1$ENGINE_REF#g" "$dir/Makefile"
    SUB_PINS="$(git -C "$dir" diff --numstat -- .github/workflows hermes.yml hermes-org.yml Makefile | grep -c . || true)"
  fi

  # c. overlays: name fica (a chave da base), newName = <registry novo>/<repo>/<target>, mesmo
  # digest; o hermes-origem.yaml registra a imagem nova (o cache confere imagem e digest).
  for f in "$dir"/infra/kubernetes/kustomize/*/overlays/*/kustomization.yaml; do
    [ -f "$f" ] || continue
    id="$(basename "$(dirname "$(dirname "$(dirname "$f")")")")"
    novo_app="$NEWREG/${repo,,}/$id"
    antes="$(overlay listar "$id" "$novo_app" "$novo_app-banco" <"$f")"
    overlay reescrever "$id" "$novo_app" "$novo_app-banco" <"$f" >"$f.novo"
    if cmp -s "$f" "$f.novo"; then rm -f "$f.novo"; else mv "$f.novo" "$f"; SUB_OVERLAYS=$((SUB_OVERLAYS + 1)); fi
    origem_f="$(dirname "$f")/hermes-origem.yaml"
    [ -f "$origem_f" ] || continue
    while IFS='|' read -r papel nome novo_nome _ nova; do
      [ -n "$nova" ] && [ "$papel" != outro ] || continue
      for antiga in "$nome" "$novo_nome"; do
        [ -n "$antiga" ] && [ "$antiga" != "$nova" ] || continue
        sed -i -E "s#^([ \t]*imagem:[ \t]*)${antiga//./\\.}([ \t]*(\#.*)?)\$#\1$nova\2#" "$origem_f"
      done
    done <<<"$antes"
  done
}

FROM_L="${FROM,,}"
ORG_L="${ORG,,}"
[ -n "$NEWREG" ] || NEWREG="ghcr.io/$ORG_L"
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

# --- 2. repositórios, versão do engine e registry ----------------------------------------------
titulo "2. Repositórios e versão do engine"
if [ "$TODOS" = true ]; then
  mapfile -t todos < <(gh repo list "$FROM" --no-archived --limit 1000 --json name --jq '.[].name' | sort)
  [ "${#todos[@]}" -gt 0 ] && [ -n "${todos[0]}" ] || { echo "nenhum repositório em $FROM" >&2; exit 2; }
  # Plataforma primeiro (na ordem de PLATAFORMA: o engine antes de quem o chama), depois produtos.
  for p in "${PLATAFORMA[@]}"; do
    for r in "${todos[@]}"; do [ "$r" = "$p" ] && REPOS+=("$r"); done
  done
  for r in "${todos[@]}"; do plataforma "$r" || REPOS+=("$r"); done
fi
[ "${#REPOS[@]}" -gt 0 ] || REPOS=("${PLATAFORMA[@]}")
for r in "${REPOS[@]}"; do
  if plataforma "$r"; then info "plataforma  $r"; else info "produto     $r"; fi
done

tags_engine="$(g ls-remote --tags --refs "$(url "$FROM" hermes-engine)" 'refs/tags/hermes/v*' 2>/dev/null \
  | sed 's#.*refs/tags/##' || true)"
if [ -z "$ENGINE_REF" ]; then
  ENGINE_REF="hermes/v$({ grep -E "$REF_RE" <<<"$tags_engine" || true; } | { grep -v -- '-rc\.' || true; } | sed 's#^hermes/v##' | sort -V | tail -1)"
  [[ "$ENGINE_REF" =~ $REF_RE ]] || { echo "nenhuma tag hermes/v* em $FROM/hermes-engine; use --engine-ref" >&2; exit 2; }
  ok "engine: $ENGINE_REF (a tag mais nova de $FROM/hermes-engine)"
elif grep -qxF "$ENGINE_REF" <<<"$tags_engine"; then
  ok "engine: $ENGINE_REF"
else
  echo "--engine-ref $ENGINE_REF não é tag de $FROM/hermes-engine" >&2
  exit 2
fi
if menor "$ENGINE_REF" hermes/v0.44.0; then
  erro "engine $ENGINE_REF: antes da v0.44.0 a imagem tem o nome antigo; use hermes/v0.44.0 ou mais nova"
fi
OLDREG="$(arquivo "$FROM/.github" hermes-org.yml HEAD | sed -n 's/^registry:[ \t]*["'\'']\{0,1\}\([^ "'\''#]*\).*/\1/p' | head -1)"
[ -n "$OLDREG" ] || OLDREG="ghcr.io/$FROM_L"
info "registry: $OLDREG → $NEWREG (imagem <registry>/<repositório>/<target>)"

declare -A PADRAO=()
for repo in "${REPOS[@]}"; do
  padrao="$(ler "repos/$FROM/$repo" '.default_branch')"
  if [ -z "$padrao" ]; then
    erro "$FROM/$repo não existe"
    continue
  fi
  PADRAO[$repo]="$padrao"
  [ "$repo" != hermes-engine ] || continue
  pin="$(arquivo "$FROM/$repo" hermes.yml "$padrao" | ref_config)"
  [ -n "$pin" ] || pin="$(arquivo "$FROM/$repo" hermes-org.yml "$padrao" | ref_config)"
  [ -n "$pin" ] || continue
  if menor "$pin" hermes/v0.43.4; then
    aviso "$repo: engine $pin (< v0.43.4) instala o engine por git+https anônimo e quebra com engine privado; o PR de referências leva para $ENGINE_REF"
  elif menor "$pin" hermes/v0.44.0; then
    aviso "$repo: engine $pin (< v0.44.0) usa o nome antigo de imagem; o PR de referências leva para $ENGINE_REF"
  elif menor "$ENGINE_REF" "$pin"; then
    aviso "$repo: engine $pin é mais novo que $ENGINE_REF: o PR de referências rebaixa (use --engine-ref $pin?)"
  else
    info "$repo: engine $pin"
  fi
done

# --- 3. pré-voo: estado que não viaja ------------------------------------------------------------
titulo "3. Pré-voo: o que fica na origem"
contar() {
  local n
  n="$(ler "$1" "$2")"
  [ "${n:-0}" -ge 100 ] 2>/dev/null && n="100+"
  printf '%s' "${n:-0}"
}
for repo in "${REPOS[@]}"; do
  [ -n "${PADRAO[$repo]:-}" ] || continue
  base="repos/$FROM/$repo"
  # PRs abertos: os do Hermes (promoção, candidata, hotfix, rollback, bump) seguram um digest.
  while IFS=$'\t' read -r num ramo titulo_pr; do
    [ -n "$num" ] || continue
    case "$ramo" in
      hermes/promover-*|hermes/candidata-*|hermes/hotfix-*|hermes/rollback-*|hermes/bump-*|hermes/reverter-bump-*|hermes/banco*)
        pendente "$repo: PR #$num do Hermes aberto ($ramo): faça o merge ou feche antes de copiar (PRs não viajam; o Hermes reabre a promoção na org nova)" ;;
      dependabot/*) info "$repo: PR #$num do Dependabot: não viaja; o Dependabot reabre na org nova" ;;
      *) pendente "$repo: PR #$num aberto ($titulo_pr): faça o merge ou feche antes de copiar; a branch vai, o PR não" ;;
    esac
  done < <(ler "$base/pulls?state=open&per_page=100" '.[] | [.number, .head.ref, (.title | .[0:60])] | @tsv')
  while IFS=$'\t' read -r num etiquetas titulo_is; do
    [ -n "$num" ] || continue
    pendente "$repo: issue #$num aberta com etiqueta $etiquetas ($titulo_is): resolva ou recrie na org nova (pedido de repo novo, segurar anel...)"
  done < <(ler "$base/issues?state=open&per_page=100" \
    '.[] | select(.pull_request | not) | select([.labels[].name | select(startswith("hermes"))] | length > 0)
     | [.number, ([.labels[].name | select(startswith("hermes"))] | join(",")), (.title | .[0:60])] | @tsv')
  while IFS=$'\t' read -r amb regras; do
    [ -n "$amb" ] || continue
    extras=""
    for tipo in variables secrets; do
      nomes="$(ler "$base/environments/$amb/$tipo" "[.${tipo}[].name] | join(\",\")")"
      [ -z "$nomes" ] || extras="$extras; $tipo: $nomes"
    done
    case "$amb" in
      dev|homolog|prod|hermes-entrega|hermes-governanca|github-pages)
        if [ -z "$extras" ]; then
          info "$repo: environment $amb (proteção: ${regras:-nenhuma}): o hermes setup org (ou o Pages) recria"
          continue
        fi ;;
    esac
    pendente "$repo: environment $amb (proteção: ${regras:-nenhuma}$extras): recrie à mão o que não é do Hermes (os valores de secret não são lidos)"
  done < <(ler "$base/environments?per_page=100" '.environments[]? | [.name, ([.protection_rules[]?.type] | join(","))] | @tsv')
  n="$(contar "$base/deployments?per_page=100" 'length')"
  [ "$n" = 0 ] || pendente "$repo: $n deployment(s) no histórico: não viajam; as métricas DORA recomeçam do zero na org nova"
  for alerta in dependabot code-scanning secret-scanning; do
    n="$(contar "$base/$alerta/alerts?state=open&per_page=100" 'length')"
    [ "$n" = 0 ] || pendente "$repo: $n alerta(s) $alerta aberto(s): não viajam; o GHAS da org nova varre de novo (waivers com justificativa: recrie)"
  done
  n="$(contar "$base/hooks?per_page=100" 'length')"
  [ "$n" = 0 ] || pendente "$repo: $n webhook(s): recrie no destino (o secret do webhook não é legível)"
  n="$(contar "$base/keys?per_page=100" 'length')"
  [ "$n" = 0 ] || pendente "$repo: $n deploy key(s): gere chaves novas no destino (a privada não sai do GitHub)"
  if existe "$base/pages"; then
    pendente "$repo: GitHub Pages ligado: ligue no destino (fonte: $(ler "$base/pages" '.build_type // "?"')); o endereço muda para a org nova"
  fi
done
info "congele a origem (sem merge nem promoção) da cópia até o merge dos PRs de referências"

# --- 4. repositórios --------------------------------------------------------------------------
titulo "4. Cópia dos repositórios ($VISIBILIDADE)"
declare -A CLASSE=()
# Situação do destino: ausente, vazio, copia-nossa ou existente (ver o cabeçalho).
classificar() {
  local repo="$1" origem destino sobra bare sha
  if ! existe "repos/$ORG/$repo"; then echo ausente; return 0; fi
  destino="$(refs "$ORG" "$repo")"
  if [ -z "$destino" ]; then echo vazio; return 0; fi
  origem="$(refs "$FROM" "$repo")"
  # As branches que a migração e o Hermes abrem no destino (PR de referências, adoção, setup org,
  # bump, promoção) não contam: não são trabalho de outra pessoa.
  sobra="$(LC_ALL=C comm -23 <(printf '%s\n' "$destino") <(printf '%s\n' "$origem") \
    | grep -Ev $'\trefs/heads/(chore/migracao-org-|hermes/)' || true)"
  if [ -z "$sobra" ]; then echo copia-nossa; return 0; fi
  # Ref do destino que a origem não tem igual: ainda é cópia nossa se a ponta é um objeto da
  # origem (a origem andou depois de uma cópia anterior). Commit que a origem não conhece é
  # trabalho de outra pessoa.
  bare="$TRABALHO/classe-$repo.git"
  if [ ! -d "$bare" ] && ! g clone -q --bare --filter=blob:none "$(url "$FROM" "$repo")" "$bare" 2>/dev/null; then
    echo existente   # sem como provar que é nossa: trata como de outra pessoa
    return 0
  fi
  while read -r sha _; do
    [ -n "$sha" ] || continue
    git -C "$bare" cat-file -e "$sha" 2>/dev/null || { echo existente; return 0; }
  done <<<"$sobra"
  echo copia-nossa
}

# Actions do repo como estavam antes da cópia (ligadas e quais ações), nunca "ligadas" à força.
actions_antes() { gh api "repos/$ORG/$1/actions/permissions" --jq '[.enabled, (.allowed_actions // "")] | @tsv' 2>/dev/null || true; }
restaurar_actions() {
  local repo="$1" ligado="$2" permitidas="$3"
  [ "$ligado" = true ] || { info "$repo: Actions continuam desligadas, como estavam antes da cópia"; return 0; }
  if [ -n "$permitidas" ]; then
    gh api -X PUT "repos/$ORG/$repo/actions/permissions" -F enabled=true -f allowed_actions="$permitidas" --silent && return 0
  fi
  gh api -X PUT "repos/$ORG/$repo/actions/permissions" -F enabled=true --silent || erro "$repo: religar as Actions"
}

copiar() {
  local repo="$1" origem destino bare padrao estado ligado permitidas
  origem="$(refs "$FROM" "$repo")"
  destino="$(refs "$ORG" "$repo")"
  # Tudo o que a origem tem já está igual no destino (branches a mais do Hermes não contam).
  if [ -n "$destino" ] && [ -z "$(LC_ALL=C comm -23 <(printf '%s\n' "$origem") <(printf '%s\n' "$destino"))" ]; then
    ok "$repo: branches e tags iguais à origem"
    return 0
  fi
  if [ -n "$destino" ]; then
    aviso "$repo: destino é uma cópia anterior; o push sem force só acrescenta o que falta"
  fi
  info "$repo: $(grep -c refs/heads/ <<<"$origem" || true) branch(es), $(grep -c refs/tags/ <<<"$origem" || true) tag(s)"
  [ "$APPLY" = true ] || { printf '  faria     copiar branches e tags de %s/%s\n' "$FROM" "$repo"; return 0; }
  bare="$TRABALHO/$repo.git"
  g clone -q --bare "$(url "$FROM" "$repo")" "$bare"
  # Sem Actions durante a cópia: o push da branch padrão dispararia o CI (e a entrega). Depois,
  # volta como estava (desligadas continuam desligadas; a lista de ações permitidas fica).
  estado="$(actions_antes "$repo")"
  ligado="${estado%%$'\t'*}"
  permitidas="${estado#*$'\t'}"
  [ "$permitidas" != "$estado" ] || permitidas=""
  [ "$ligado" != true ] || gh api -X PUT "repos/$ORG/$repo/actions/permissions" -F enabled=false --silent
  if g -C "$bare" push -q "$(url "$ORG" "$repo")" 'refs/heads/*:refs/heads/*' 'refs/tags/*:refs/tags/*'; then
    printf '  feito     %s: branches e tags copiados\n' "$repo"
  else
    erro "$repo: push recusado (divergência no destino?); nada foi forçado"
  fi
  padrao="${PADRAO[$repo]:-main}"
  gh api -X PATCH "repos/$ORG/$repo" -f default_branch="$padrao" --silent || erro "$repo: branch padrão"
  restaurar_actions "$repo" "${ligado:-true}" "$permitidas"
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

# O que fazer com um arquivo que existe nos dois lados com conteúdo diferente.
dica() {
  case "$1" in
    CODEOWNERS|.github/CODEOWNERS|docs/CODEOWNERS)
      echo "una as regras à mão (vale a última linha que casa: a ordem importa)" ;;
    README*|*/README*) echo "mescle o texto à mão" ;;
    hermes-org.yml) echo "configuração do Hermes na org: una à mão antes do hermes setup org (ele regrava este arquivo)" ;;
    .github/workflows/*) echo "workflow com o mesmo nome: compare e una à mão" ;;
    .gitignore|.gitattributes|.editorconfig|*/.gitignore) echo "una as linhas dos dois" ;;
    LICENSE*|SECURITY.md|CONTRIBUTING.md|CODE_OF_CONDUCT.md|SUPPORT.md|FUNDING.yml|.github/ISSUE_TEMPLATE/*|ISSUE_TEMPLATE/*|.github/PULL_REQUEST_TEMPLATE*|.github/pull_request_template.md|PULL_REQUEST_TEMPLATE*|pull_request_template.md|profile/*|workflow-templates/*)
      echo "arquivo da comunidade da org: fica o do destino; acrescente à mão o que o Hermes precisar" ;;
    *) echo "compare e una à mão" ;;
  esac
}
# Lista de caminhos para o corpo do PR, com teto (o corpo do PR tem limite de tamanho).
# shellcheck disable=SC2016 # crases do Markdown, não expansão
lista_md() {
  local teto=300 i=0 c
  for c in "$@"; do
    i=$((i + 1))
    if [ "$i" -gt "$teto" ]; then printf -- '- … e mais %d\n' "$(($# - teto))"; break; fi
    printf -- '- `%s`\n' "$c"
  done
}

# Modo mesclar: o destino tem trabalho próprio. Nada do que existe muda: só um PR na branch padrão
# dele com os arquivos da origem que faltam (as referências já trocadas para a org nova).
# Deixa em MESCLA_NOVOS, MESCLA_CONFLITOS, MESCLA_IGUAIS e MESCLA_SUBMODULOS o plano.
MESCLA_NOVOS=()
MESCLA_CONFLITOS=()
MESCLA_SUBMODULOS=()
MESCLA_IGUAIS=0
planejar_mescla() {
  local origem="$1" destino="$2" linha modo caminho pai conflito
  MESCLA_NOVOS=()
  MESCLA_CONFLITOS=()
  MESCLA_SUBMODULOS=()
  MESCLA_IGUAIS=0
  while IFS= read -r -d '' linha; do
    modo="${linha%% *}"
    caminho="${linha#*$'\t'}"
    if [ "$modo" = 160000 ]; then MESCLA_SUBMODULOS+=("$caminho"); continue; fi
    if [ -e "$destino/$caminho" ] || [ -L "$destino/$caminho" ]; then
      # Igual ao desejado (referências trocadas) ou ao original da origem: nada a fazer.
      if { [ -f "$destino/$caminho" ] && cmp -s "$origem/$caminho" "$destino/$caminho"; } \
        || { [ -f "$destino/$caminho" ] && git -C "$origem" cat-file blob "HEAD:$caminho" 2>/dev/null | cmp -s - "$destino/$caminho"; }; then
        MESCLA_IGUAIS=$((MESCLA_IGUAIS + 1))
      else
        MESCLA_CONFLITOS+=("$caminho")
      fi
      continue
    fi
    # Um diretório do caminho é arquivo no destino: também é conflito.
    conflito=false
    pai="$(dirname "$caminho")"
    while [ "$pai" != . ] && [ "$pai" != / ]; do
      if [ -e "$destino/$pai" ] && [ ! -d "$destino/$pai" ]; then conflito=true; break; fi
      pai="$(dirname "$pai")"
    done
    if [ "$conflito" = true ]; then MESCLA_CONFLITOS+=("$caminho"); else MESCLA_NOVOS+=("$caminho"); fi
  done < <(git -C "$origem" ls-files -s -z)
}

# shellcheck disable=SC2016 # crases do Markdown, não expansão
mesclar() {
  local repo="$1" padrao_dst origem destino c pr corpo autor=()
  origem="$TRABALHO/mesclar-$repo-origem"
  destino="$TRABALHO/mesclar-$repo-destino"
  padrao_dst="$(ler "repos/$ORG/$repo" '.default_branch')"
  padrao_dst="${padrao_dst:-main}"
  rm -rf "$origem" "$destino"
  if ! g clone -q --depth 1 --branch "${PADRAO[$repo]}" "$(url "$FROM" "$repo")" "$origem" 2>/dev/null; then
    erro "$repo: clone da origem"
    return 0
  fi
  if ! g clone -q --depth 1 --branch "$padrao_dst" "$(url "$ORG" "$repo")" "$destino" 2>/dev/null; then
    erro "$repo: clone de $ORG/$repo ($padrao_dst)"
    return 0
  fi
  # O conteúdo desejado é o da origem com as referências da org nova (o mesmo do --trocar-refs).
  substituir "$origem" "$repo"
  planejar_mescla "$origem" "$destino"
  info "$repo: ${#MESCLA_NOVOS[@]} arquivo(s) novo(s), ${#MESCLA_CONFLITOS[@]} conflito(s), $MESCLA_IGUAIS igual(is) (base: $padrao_dst de $ORG/$repo)"
  for c in "${MESCLA_NOVOS[@]}"; do printf '  +         %s: %s\n' "$repo" "$c"; done
  for c in "${MESCLA_CONFLITOS[@]}"; do
    pendente "$repo: $c existe em $ORG com outro conteúdo: não sobrescrito; $(dica "$c")"
  done
  for c in "${MESCLA_SUBMODULOS[@]}"; do
    pendente "$repo: submódulo $c não é copiado: acrescente à mão se fizer falta"
  done
  if [ "$repo" = .github ]; then
    pendente ".github já existia em $ORG: mantenha o .github fora de governanca.repositorios (lá o setup org deixaria o repo só com squash e poria o ruleset hermes-main, que exige o check Hermes CI); mesmo fora da lista, o setup org põe o ruleset hermes-org (PR obrigatório) e o environment hermes-governanca no .github: combine com os donos antes"
  fi
  if [ "${#MESCLA_NOVOS[@]}" -eq 0 ]; then
    ok "$repo: nada a acrescentar"
    return 0
  fi
  pr="$(ler "repos/$ORG/$repo/pulls?head=$ORG:$RAMO_ADOCAO&state=open" '.[0].html_url // ""')"
  if [ -n "$pr" ]; then
    ok "$repo: PR de adoção já aberto ($pr): revise e faça o merge; a branch não é reescrita"
    return 0
  fi
  if [ "$APPLY" != true ]; then
    printf '  faria     %s: PR %s → %s com %d arquivo(s) novo(s) (nada existente muda)\n' \
      "$repo" "$RAMO_ADOCAO" "$padrao_dst" "${#MESCLA_NOVOS[@]}"
    return 0
  fi
  if [ -n "$(g ls-remote --heads "$(url "$ORG" "$repo")" "refs/heads/$RAMO_ADOCAO" 2>/dev/null)" ]; then
    erro "$repo: a branch $RAMO_ADOCAO já existe em $ORG/$repo sem PR aberto: abra o PR dela ou apague-a e rode de novo (nada foi sobrescrito)"
    return 0
  fi
  for c in "${MESCLA_NOVOS[@]}"; do
    mkdir -p "$destino/$(dirname "$c")"
    cp -P --preserve=mode "$origem/$c" "$destino/$c"
  done
  git -C "$destino" switch -q -c "$RAMO_ADOCAO"
  printf '%s\0' "${MESCLA_NOVOS[@]}" | git -C "$destino" add --pathspec-from-file=- --pathspec-file-nul
  mapfile -t autor < <(autor_git)
  git -C "$destino" -c user.name="${autor[0]}" -c user.email="${autor[1]}" \
    commit -q -m "chore: adoção do Hermes na org $ORG"
  if ! g -C "$destino" push -q origin "$RAMO_ADOCAO"; then
    erro "$repo: push da branch $RAMO_ADOCAO"
    return 0
  fi
  corpo="$TRABALHO/corpo-$repo.md"
  {
    printf 'Acrescenta os arquivos do Hermes que vêm de `%s/%s` (%s) e ainda não existem aqui, com as referências já trocadas para `%s` (callers, `engine.repo`, registry, versão do engine `%s`, overlays).\n\n' \
      "$FROM" "$repo" "${PADRAO[$repo]}" "$ORG" "$ENGINE_REF"
    printf '**Nada do que já existe neste repositório muda**: nenhum arquivo é alterado ou apagado, e branches, tags, branch padrão, Actions, configurações e Releases ficam como estão.\n\n'
    printf '### Arquivos novos (%d)\n\n' "${#MESCLA_NOVOS[@]}"
    lista_md "${MESCLA_NOVOS[@]}"
    if [ "${#MESCLA_CONFLITOS[@]}" -gt 0 ]; then
      printf '\n### Conflitos: já existem aqui com outro conteúdo (%d)\n\nNão foram sobrescritos. Una à mão, num PR à parte, o que o Hermes precisar:\n\n' "${#MESCLA_CONFLITOS[@]}"
      for c in "${MESCLA_CONFLITOS[@]:0:300}"; do printf -- '- `%s`: %s\n' "$c" "$(dica "$c")"; done
      [ "${#MESCLA_CONFLITOS[@]}" -le 300 ] || printf -- '- … e mais %d\n' "$((${#MESCLA_CONFLITOS[@]} - 300))"
    fi
    printf '\n%d arquivo(s) iguais já estavam aqui.\n' "$MESCLA_IGUAIS"
    if [ "${#MESCLA_SUBMODULOS[@]}" -gt 0 ]; then
      printf '\n### Submódulos (não copiados)\n\n'
      lista_md "${MESCLA_SUBMODULOS[@]}"
    fi
    if [ "$repo" = .github ]; then
      printf '\n### Antes do `hermes setup org`\n\nMesmo com o `.github` fora de `governanca.repositorios`, o `hermes setup org` põe aqui o ruleset `hermes-org` (PR obrigatório na branch padrão, sem force push nem apagar a branch), cria o environment `hermes-governanca` e grava `hermes-org.yml` e os callers `hermes-*` **direto na branch padrão** se ela ainda não estiver protegida (por PR, se estiver): rode o setup org só depois do merge deste PR. Pôr o `.github` em `governanca.repositorios` deixaria o repo só com squash e com o ruleset `hermes-main`, que exige o check `Hermes CI`: não faça sem o acordo dos donos.\n'
    fi
    printf '\nGerado por `scripts/migrar-repos.sh` (modo mesclar).\n'
  } >"$corpo"
  fazer "$repo: PR de adoção ($RAMO_ADOCAO → $padrao_dst)" gh pr create -R "$ORG/$repo" \
    --base "$padrao_dst" --head "$RAMO_ADOCAO" --title "chore: adoção do Hermes na org $ORG" --body-file "$corpo"
}

for repo in "${REPOS[@]}"; do
  [ -n "${PADRAO[$repo]:-}" ] || continue
  CLASSE[$repo]="$(classificar "$repo")"
  case "${CLASSE[$repo]}" in
    ausente)
      info "$repo: ausente em $ORG: cria e copia"
      fazer "criar $ORG/$repo ($VISIBILIDADE, sem wiki, vazio)" gh api "orgs/$ORG/repos" \
        -f name="$repo" -f visibility="$VISIBILIDADE" -F has_wiki=false -F auto_init=false
      if [ "$APPLY" = true ] && ! existe "repos/$ORG/$repo"; then
        continue
      fi ;;
    vazio) ok "$repo: vazio em $ORG (sem commits): copia" ;;
    copia-nossa) ok "$repo: copia-nossa em $ORG (só commits de $FROM): completa a cópia" ;;
    existente)
      aviso "$repo: existente em $ORG, com commits que não vieram de $FROM: modo mesclar (sem push de branches e tags, sem mexer na branch padrão, nas Actions, nas configurações nem nas Releases)"
      mesclar "$repo"
      continue ;;
  esac
  copiar "$repo"
  releases "$repo"
done

# --- 5. targets e imagens implantadas -----------------------------------------------------------
titulo "5. Targets e imagens implantadas"
FERRAMENTA=""
if command -v crane >/dev/null; then FERRAMENTA=crane
elif command -v oras >/dev/null; then FERRAMENTA=oras
elif command -v docker >/dev/null && [[ "$(docker buildx imagetools inspect --help 2>&1)" == *--raw* ]]; then
  FERRAMENTA=buildx   # o docker de verdade: o emulado pelo podman não tem imagetools
elif command -v skopeo >/dev/null; then FERRAMENTA=skopeo
fi
# Manifesto bruto de uma referência (o digest é o sha256 dele).
manifesto() {
  case "$FERRAMENTA" in
    crane) crane manifest "$1" ;;
    oras) oras manifest fetch "$1" ;;
    buildx) docker buildx imagetools inspect --raw "$1" ;;
    skopeo) skopeo inspect --raw "docker://$1" ;;
  esac
}
digest_de() {
  local soma
  soma="$(manifesto "$1" 2>/dev/null | sha256sum)" || return 1
  [ "${soma%% *}" != e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 ] || return 1
  printf 'sha256:%s' "${soma%% *}"
}
# Copia sem assinaturas nem atestações (elas valem só para a identidade da org antiga).
copiar_ref() {
  case "$FERRAMENTA" in
    crane) crane copy "$1" "$2" ;;
    oras) oras cp "$1" "$2" ;;
    buildx) docker buildx imagetools create --tag "$2" "$1" ;;
    skopeo) skopeo copy --all --preserve-digests "docker://$1" "docker://$2" ;;
  esac
}
declare -A IMAGEM_VISTA=()
# imagem: origem (com @digest ou :tag), destino sem tag, etiqueta no destino, digest esperado.
copiar_imagem() {
  local origem="$1" destino="$2" etiqueta="$3" digest="$4" rotulo="$5"
  [ -z "${IMAGEM_VISTA[$destino:$etiqueta@$digest]:-}" ] || return 0
  IMAGEM_VISTA[$destino:$etiqueta@$digest]=1
  if [ "$COPIAR_IMAGENS" != true ]; then
    info "$rotulo: $origem → $destino@${digest:-?} (use --copiar-imagens)"
    return 0
  fi
  if [ -z "$FERRAMENTA" ]; then
    if [ "$APPLY" = true ]; then
      erro "$rotulo: nenhuma ferramenta de cópia (instale crane, oras, docker buildx ou skopeo)"
    else
      printf '  faria     %s: copiar %s → %s:%s (sem ferramenta aqui: instale crane, oras, docker buildx ou skopeo)\n' "$rotulo" "$origem" "$destino" "$etiqueta"
    fi
    return 0
  fi
  local obtido
  if [ -n "$digest" ] && [ "$(digest_de "$destino@$digest" || true)" = "$digest" ] \
    && [ "$(digest_de "$destino:$etiqueta" || true)" = "$digest" ]; then
    ok "$rotulo: $destino@$digest já no registry novo"
    return 0
  fi
  # Etiqueta que já existe no registry novo com outro conteúdo é de outra pessoa: nunca sobrescreve.
  obtido="$(digest_de "$destino:$etiqueta" || true)"
  if [ -n "$obtido" ] && [ "$obtido" != "$digest" ]; then
    pendente "$rotulo: $destino:$etiqueta já existe no registry novo com outro digest ($obtido): não sobrescrito; use outra etiqueta e ajuste quem a usa"
    return 0
  fi
  if [ "$APPLY" != true ]; then
    printf '  faria     %s: copiar %s → %s:%s (mesmo digest)\n' "$rotulo" "$origem" "$destino" "$etiqueta"
    return 0
  fi
  if ! copiar_ref "$origem" "$destino:$etiqueta" >/dev/null; then
    erro "$rotulo: cópia de $origem falhou (login nos dois registries?)"
    return 0
  fi
  obtido="$(digest_de "$destino:$etiqueta" || true)"
  if [ -n "$digest" ] && [ "$obtido" != "$digest" ]; then
    erro "$rotulo: digest mudou na cópia ($digest → ${obtido:-?}); não use $destino:$etiqueta"
  else
    printf '  feito     %s: %s@%s\n' "$rotulo" "$destino" "${obtido:-$digest}"
  fi
}

declare -A VISTO=()
for repo in "${REPOS[@]}"; do
  padrao="${PADRAO[$repo]:-}"
  [ -n "$padrao" ] || continue
  repo_img="${repo,,}"
  mapfile -t arvore < <(ler "repos/$FROM/$repo/git/trees/$padrao?recursive=1" \
    '.tree[] | select(.type == "blob") | .path | select(startswith("infra/kubernetes/kustomize/"))')
  for caminho in "${arvore[@]}"; do
    [ -n "$caminho" ] || continue
    id="$(cut -d/ -f4 <<<"$caminho")"
    [[ "$caminho" == */base/kustomization.yaml ]] && VISTO["$repo/$id"]=1
    [[ "$caminho" =~ ^infra/kubernetes/kustomize/[^/]+/overlays/([^/]+)/kustomization\.yaml$ ]] || continue
    amb="${BASH_REMATCH[1]}"
    conteudo="$(arquivo "$FROM/$repo" "$caminho" "$padrao")"
    if [ "$amb" = prod ] && ! grep -q 'digest:' <<<"$conteudo"; then
      pendente "$repo/$caminho sem digest: apague o overlay (a primeira promoção para prod o recria) ou o primeiro PR que mexer em prod reprova com CFG011"
    fi
    novo_app="$NEWREG/$repo_img/$id"
    while IFS='|' read -r papel nome novo_nome digest nova; do
      [ -n "$digest" ] || continue
      atual="${novo_nome:-$nome}"
      if [ "$papel" = outro ]; then
        pendente "$repo/$id/$amb: imagem $atual não é do target: fica como está (copie à mão se vier do registry antigo)"
        continue
      fi
      copiar_imagem "$atual@$digest" "$nova" "migrado-${digest#sha256:}" "$digest" "$repo/$id/$amb ($papel)"
    done < <(overlay listar "$id" "$novo_app" "$novo_app-banco" <<<"$conteudo")
  done
  # Base das imagens de migração (FROM do Dockerfile gerado): mesma etiqueta no registry novo.
  base_lb="$(arquivo "$FROM/$repo" hermes.yml "$padrao" | sed -n 's/^[ \t]*imagem_base:[ \t]*["'\'']\{0,1\}\([^ "'\''#]*\).*/\1/p' | head -1)"
  if [ -n "$base_lb" ] && [[ "$base_lb" == "$OLDREG"/* ]] && [[ "$base_lb" == *:* ]]; then
    destino_lb="$NEWREG/${base_lb#"$OLDREG"/}"
    digest_lb=""
    [ -z "$FERRAMENTA" ] || [ "$COPIAR_IMAGENS" != true ] || digest_lb="$(digest_de "$base_lb" || true)"
    copiar_imagem "$base_lb" "${destino_lb%:*}" "${destino_lb##*:}" "$digest_lb" "$repo: imagem_base"
  fi
done
if [ "$COPIAR_IMAGENS" = true ]; then
  info "ferramenta de cópia: ${FERRAMENTA:-nenhuma}; assinaturas e atestações não vão (valem só para a org antiga)"
  pendente "imagens copiadas sem assinatura válida na org nova: o Argo CD do cluster novo roda os digests copiados, mas a próxima promoção precisa de build novo (push na main) assinado na org nova"
  pendente "pacotes copiados no GHCR: dê leitura ao repositório (Manage Actions access) e ao token do cluster em cada <repositório>/<target> e -banco"
fi
if [ "${#VISTO[@]}" -gt 0 ]; then info "${#VISTO[@]} target(s) conferido(s)"; else info "nenhum target nos repositórios pedidos"; fi

# --- 6. variables e secrets do repositório ----------------------------------------------------------
titulo "6. Variables e secrets dos repositórios"
# Os da org o bootstrap recria.
for repo in "${REPOS[@]}"; do
  [ -n "${PADRAO[$repo]:-}" ] || continue
  for v in $(ler "repos/$FROM/$repo/actions/variables" '.variables[].name'); do
    valor="$(ler "repos/$FROM/$repo/actions/variables/$v" '.value')"
    if [ "$v" = HERMES_REGISTRY ]; then
      pendente "$repo: não recrie a variable HERMES_REGISTRY (na origem: $valor): desde o engine v0.44.0 a imagem já leva o nome do repositório e o registry vem do hermes-org.yml"
      continue
    fi
    if [ "${CLASSE[$repo]:-}" = existente ] && existe "repos/$ORG/$repo/actions/variables/$v"; then
      pendente "$repo: a variable $v já existe em $ORG/$repo: mantenha a de lá (na origem: ${valor//$FROM_L/$ORG_L}); só troque com o acordo dos donos"
      continue
    fi
    pendente "$repo: recrie a variable $v (na origem: ${valor//$FROM_L/$ORG_L})"
  done
  for v in $(ler "repos/$FROM/$repo/actions/secrets" '.secrets[].name'); do
    if [ "${CLASSE[$repo]:-}" = existente ] && existe "repos/$ORG/$repo/actions/secrets/$v"; then
      pendente "$repo: o secret $v já existe em $ORG/$repo: não grave por cima sem o acordo dos donos"
      continue
    fi
    pendente "$repo: recrie o secret $v (valor novo, nunca copiado)"
  done
done

# --- 7. referências à org antiga, versão do engine e overlays -------------------------------------
titulo "7. Referências a $FROM, engine $ENGINE_REF e overlays"
trocar() {
  local repo="$1"
  local dir="$TRABALHO/$repo" branch="chore/migracao-org-$ORG_L" restantes fonte="$ORG"
  local autor=()
  if [ "${CLASSE[$repo]:-}" = existente ]; then
    info "$repo: modo mesclar: as referências vão no PR de adoção ($RAMO_ADOCAO), só nos arquivos novos; os arquivos que já eram do destino não são tocados"
    return 0
  fi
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
  substituir "$dir" "$repo"

  if git -C "$dir" diff --quiet; then
    ok "$repo: nada a trocar (referências, engine e overlays já no destino)"
    return 0
  fi
  info "$repo: $SUB_ARQUIVOS arquivo(s) citavam $FROM; $SUB_PINS arquivo(s) com a versão do engine; $SUB_OVERLAYS overlay(s) com newName"
  restantes="$(git -C "$dir" grep -n -I -i -F "$FROM" -- . "${EXCLUIR[@]}" || true)"
  if [ -n "$restantes" ]; then
    pendente "$repo: $(wc -l <<<"$restantes") linha(s) ainda citam $FROM (nome de exibição, texto): revise no PR"
  fi
  git -C "$dir" diff --stat | tail -1 | sed 's/^/  ·         /'
  if [ "$TROCAR" != true ]; then
    pendente "$repo: referências a $FROM, engine e overlays (use --trocar-refs)"
    return 0
  fi
  [ "$APPLY" = true ] || { printf '  faria     %s: PR com as trocas\n' "$repo"; return 0; }
  git -C "$dir" switch -q -c "$branch"
  git -C "$dir" add -u
  mapfile -t autor < <(autor_git)
  git -C "$dir" -c user.name="${autor[0]}" -c user.email="${autor[1]}" \
    commit -q -m "chore: referências da org $ORG"
  g -C "$dir" push -q -u origin "$branch" || { erro "$repo: push da branch"; return 0; }
  fazer "$repo: PR de referências" gh pr create -R "$ORG/$repo" --head "$branch" \
    --title "chore: referências da org $ORG" \
    --body "Troca as referências a \`$FROM\` (callers, engine.repo, registry, CODEOWNERS, Pages) por \`$ORG\`, fixa o engine em \`$ENGINE_REF\` (callers, \`engine-ref\`, \`engine.ref\`, Makefile) e aponta os overlays para \`$NEWREG/${repo,,}/<target>\` com o mesmo digest: o \`name\` (a chave da base) fica e a imagem nova vai em \`newName\`, como a promoção do engine faz desde a v0.44 (ADR 0039). Gerado por \`scripts/migrar-repos.sh\`; CHANGELOG, ADRs, candidatas e hotfixes ficam como histórico."
}
for repo in "${REPOS[@]}"; do
  [ -n "${PADRAO[$repo]:-}" ] || continue
  trocar "$repo"
done

# --- 8. depois deste script -------------------------------------------------------------------
titulo "8. Passos seguintes (o script não faz)"
cat <<EOF
  1. hermes setup org $ORG --config hermes-org.yml (simulação) e --apply: rulesets, fila de merge,
     environments e variables. Com a fila de merge, enfileire os PRs com 'gh pr merge N' (sem
     --squash: o gh recusa a estratégia quando a fila define; e nunca --delete-branch).
  2. Merge dos PRs de referências: plataforma primeiro (.github), depois os produtos.
  3. hermes-liquibase: gh workflow run hermes-liquibase.yml -R $ORG/hermes-engine --ref $ENGINE_REF.
  4. Primeiro push na main de cada produto: build e assinatura na org nova (a próxima promoção
     precisa dele; os digests copiados não têm assinatura válida em $ORG).
  5. Argo CD: repoURL e registry para $ORG; a origem fica congelada até o passo 10 do roteiro.
EOF
MESCLADOS=()
for repo in "${!CLASSE[@]}"; do [ "${CLASSE[$repo]}" != existente ] || MESCLADOS+=("$repo"); done
if [ "${#MESCLADOS[@]}" -gt 0 ]; then
  cat <<EOF
  Repositórios que já existiam em $ORG (modo mesclar): ${MESCLADOS[*]}
     - antes do passo 1: merge do PR de adoção ($RAMO_ADOCAO) de cada um e os conflitos unidos à
       mão. Com o .github sem proteção, o setup org grava hermes-org.yml e os callers direto na
       branch padrão (por cima do que tiver o mesmo nome);
     - deixe-os fora de governanca.repositorios até os donos concordarem: lá o setup org troca as
       opções de merge (só squash, apaga a branch no merge) e põe o ruleset hermes-main, que exige
       o check Hermes CI.
EOF
fi

titulo "Resumo"
echo "  ${#REPOS[@]} repositório(s); engine $ENGINE_REF; registry $NEWREG"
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
