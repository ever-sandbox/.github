#!/usr/bin/env bash
# Prepara uma org nova (GitHub Enterprise) para receber o Hermes. Roteiro completo:
# docs/migracao-enterprise.md.
#
# Uso:
#   scripts/bootstrap-enterprise.sh --org NOVA_ORG --from ORG_ANTIGA            # simulação
#   scripts/bootstrap-enterprise.sh --org NOVA_ORG --from ORG_ANTIGA --apply    # executa
#
# Opções:
#   --org NOME              org de destino (obrigatória)
#   --from NOME             org de origem, só lida (obrigatória)
#   --apply                 executa; sem ela, só mostra o que faria
#   --engine-ref TAG        hermes/vX.Y.Z da variable HERMES_ENGINE_REF (padrão: a da origem)
#   --runner LABEL          variable HERMES_RUNNER (padrão: a da origem, ou ubuntu-latest)
#   --squad NOME            cria NOME, NOME-lead e NOME-release-manager (repetível)
#   --copiar-times          recria na destino os times da origem (nome, descrição, pai; sem membros)
#   --produto REPO          repositório de produto (repetível; padrão: os da origem com o
#                           environment hermes-entrega)
#   --governanca-client-id ID / --leitura-client-id ID / --entrega-client-id ID
#                           client IDs das Apps (não são segredo), gravados como variables da org
#   --sobrescrever          troca variable da org e environment hermes-governanca que já existem
#                           com outro valor (sem ela: "existe (diferente: manter)" e pendência)
#
# Org que já está em uso: nada que já existe é sobrescrito sem --sobrescrever. Variable igual
# mostra "existe (igual)"; diferente, "existe (diferente: manter)". Times que já existem nunca
# mudam (nem com --sobrescrever); secrets nunca são gravados nem lidos.
#
# O que faz (idempotente: rodar de novo só mostra "ok"):
#   1. confere o plano e as configurações da org (só lê);
#   2. cria os times da plataforma, os squads pedidos e, com --copiar-times, os da origem;
#   3. grava as variables da org (HERMES_ENGINE_REPO, HERMES_ENGINE_REF, HERMES_REGISTRY,
#      HERMES_RUNNER e os client IDs informados);
#   4. libera os workflows reutilizáveis do hermes-engine para os repositórios da org;
#   5. cria o environment hermes-governanca no .github (só a branch padrão, sem revisores);
#   6. lista os secrets que faltam (só nomes; nenhum valor é lido nem mostrado);
#   7. procura referências à org de origem nos arquivos que o Hermes lê;
#   8. lista os passos manuais (Apps, pacotes, portal, Argo CD).
#
# Precisa de: gh autenticado como owner da org de destino (escopos admin:org, repo, workflow).
# Não pede nada no terminal e nunca imprime valor de secret.
set -euo pipefail

ORG=""
FROM=""
APPLY=false
ENGINE_REF=""
RUNNER=""
COPIAR_TIMES=false
SOBRESCREVER=false
SQUADS=()
PRODUTOS=()
declare -A CLIENT_IDS=()

# Repositórios da plataforma (vão para a org nova com o mesmo nome).
PLATAFORMA=(hermes-engine hermes-portal hermes-docs .github hermes-politicas)
# Times que o Hermes usa por nome: CODEOWNERS do engine e dos docs, quebra-vidro (ADR 0036)
# e o dono das migrações de banco (DB003). Os nomes podem mudar: ajuste aqui e no hermes-org.yml.
TIMES_PLATAFORMA=(plataforma-hermes hermes-emergencia banco-de-dados)

PENDENTES=()
ERROS=0

uso() {
  awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
  exit "${1:-0}"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --org) ORG="${2:-}"; shift 2 ;;
    --from) FROM="${2:-}"; shift 2 ;;
    --apply) APPLY=true; shift ;;
    --engine-ref) ENGINE_REF="${2:-}"; shift 2 ;;
    --runner) RUNNER="${2:-}"; shift 2 ;;
    --squad) SQUADS+=("${2:-}"); shift 2 ;;
    --copiar-times) COPIAR_TIMES=true; shift ;;
    --sobrescrever) SOBRESCREVER=true; shift ;;
    --produto) PRODUTOS+=("${2:-}"); shift 2 ;;
    --governanca-client-id) CLIENT_IDS[HERMES_GOVERNANCA_CLIENT_ID]="${2:-}"; shift 2 ;;
    --leitura-client-id) CLIENT_IDS[HERMES_LEITURA_CLIENT_ID]="${2:-}"; shift 2 ;;
    --entrega-client-id) CLIENT_IDS[HERMES_ENTREGA_CLIENT_ID]="${2:-}"; shift 2 ;;
    -h|--help) uso 0 ;;
    *) echo "opção desconhecida: $1" >&2; uso 2 ;;
  esac
done

NOME_VALIDO='^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$'
for par in "org:$ORG" "from:$FROM"; do
  valor="${par#*:}"
  if [ -z "$valor" ]; then
    echo "--${par%%:*} é obrigatória" >&2
    uso 2
  fi
  if ! [[ "$valor" =~ $NOME_VALIDO ]]; then
    echo "--${par%%:*} inválida: $valor" >&2
    exit 2
  fi
done
if [ "${ORG,,}" = "${FROM,,}" ]; then
  echo "--org e --from são a mesma org" >&2
  exit 2
fi
if [ -n "$ENGINE_REF" ] && ! [[ "$ENGINE_REF" =~ ^hermes/v[0-9]+\.[0-9]+\.[0-9]+(-rc\.[0-9]+)?$ ]]; then
  echo "--engine-ref precisa ser hermes/vX.Y.Z: $ENGINE_REF" >&2
  exit 2
fi
for s in "${SQUADS[@]}" "${PRODUTOS[@]}"; do
  if ! [[ "$s" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "nome inválido: $s" >&2
    exit 2
  fi
done

command -v gh >/dev/null || { echo "gh não encontrado" >&2; exit 2; }
gh auth status >/dev/null 2>&1 || { echo "gh sem login: rode gh auth login" >&2; exit 2; }

# ---------------------------------------------------------------------------------------------
titulo() { printf '\n== %s\n' "$*"; }
ok() { printf '  ok        %s\n' "$*"; }
info() { printf '  ·         %s\n' "$*"; }
aviso() { printf '  ⚠         %s\n' "$*"; }
pendente() {
  printf '  pendente  %s\n' "$*"
  PENDENTES+=("$*")
}
erro() {
  printf '  ✗         %s\n' "$*" >&2
  ERROS=$((ERROS + 1))
}

# Executa com --apply; sem ele, só conta o que faria. O primeiro argumento descreve a ação.
fazer() {
  local descricao="$1"
  shift
  if [ "$APPLY" = true ]; then
    if "$@" >/dev/null; then
      printf '  feito     %s\n' "$descricao"
    else
      erro "falhou: $descricao"
    fi
  else
    printf '  faria     %s\n' "$descricao"
  fi
}

existe() { gh api "$1" --silent >/dev/null 2>&1; }
# Saída do jq, ou nada se a API recusar (o gh escreve o corpo do erro na saída padrão).
ler() {
  local saida
  if saida="$(gh api "$1" --jq "$2" 2>/dev/null)"; then
    printf '%s' "$saida"
  fi
}

ORG_L="${ORG,,}"
REGISTRY="ghcr.io/$ORG_L"

if [ "$APPLY" = true ]; then
  echo "Modo: APLICAR em $ORG (origem $FROM, só leitura)"
else
  echo "Modo: SIMULAÇÃO (nada muda). Para executar: --apply"
fi

# --- 1. org -----------------------------------------------------------------------------------
titulo "1. Org $ORG"
if ! existe "orgs/$ORG"; then
  echo "org $ORG não existe ou o gh não a enxerga" >&2
  exit 2
fi
if ! existe "orgs/$FROM"; then
  echo "org de origem $FROM não existe ou o gh não a enxerga" >&2
  exit 2
fi
plano="$(ler "orgs/$ORG" '.plan.name // "?"')"
info "plano: $plano"
case "$plano" in
  enterprise) ok "plano enterprise" ;;
  "?") aviso "não consegui ler o plano (o gh precisa ser owner da org)" ;;
  *) aviso "plano $plano: rulesets, environments e GHAS em repo privado exigem Enterprise" ;;
esac
while IFS=$'\t' read -r chave valor; do
  [ -n "$chave" ] || continue
  info "$chave: $valor"
done < <(ler "orgs/$ORG" '{
    "permissão base": .default_repository_permission,
    "membro cria repo público": .members_can_create_public_repositories,
    "GHAS em repo novo": .advanced_security_enabled_for_new_repositories,
    "secret scanning em repo novo": .secret_scanning_enabled_for_new_repositories,
    "push protection em repo novo": .secret_scanning_push_protection_enabled_for_new_repositories,
    "2FA obrigatório": .two_factor_requirement_enabled
  } | to_entries[] | [.key, (.value | tostring)] | @tsv')
if [ "$(ler "orgs/$ORG" '.secret_scanning_push_protection_enabled_for_new_repositories')" != "true" ]; then
  pendente "ligar secret scanning + push protection para repositórios novos (Settings > Code security)"
fi
acoes="$(ler "orgs/$ORG/actions/permissions" '.allowed_actions // "?"')"
info "Actions permitidas: $acoes"
if [ "$acoes" = "local_only" ]; then
  pendente "Actions só locais: libere actions/*, docker/*, astral-sh/setup-uv e sigstore/cosign-installer"
fi
token_padrao="$(ler "orgs/$ORG/actions/permissions/workflow" '.default_workflow_permissions // "?"')"
info "token padrão dos workflows: $token_padrao"
[ "$token_padrao" = "read" ] || pendente "token padrão dos workflows: deixe só leitura (Settings > Actions > General)"

# --- 2. times ---------------------------------------------------------------------------------
titulo "2. Times"
# nome|privacidade|pai|descrição; pais antes dos filhos. O separador não é espaço: com tab, o
# read juntaria os campos vazios.
times=()
for t in "${TIMES_PLATAFORMA[@]}"; do
  times+=("$t|closed||Hermes: $t")
done
for s in "${SQUADS[@]}"; do
  times+=("$s|closed||Squad $s")
done
for s in "${SQUADS[@]}"; do
  times+=("$s-lead|closed|$s|Liderança de $s (aprova promoção)")
  times+=("$s-release-manager|closed|$s|Release managers de $s")
done
if [ "$COPIAR_TIMES" = true ]; then
  if origem="$(gh api --paginate "orgs/$FROM/teams" \
    --jq 'sort_by(.parent != null) | .[] | [.slug, .privacy, (.parent.slug // ""), (.description // "" | gsub("[|\n]"; " "))] | join("|")' 2>/dev/null)"; then
    while IFS= read -r linha; do
      if [ -n "$linha" ]; then
        times+=("$linha")
      fi
    done <<<"$origem"
  else
    erro "não consegui listar os times de $FROM (o gh precisa ser membro da org de origem)"
  fi
fi
declare -A vistos=()
for linha in "${times[@]}"; do
  IFS='|' read -r slug privacidade pai descricao <<<"$linha"
  [ -z "${vistos[$slug]:-}" ] || continue
  vistos[$slug]=1
  if existe "orgs/$ORG/teams/$slug"; then
    # Time que já existe nunca muda (nem com --sobrescrever): membros, pai e descrição são da org.
    atual="$(ler "orgs/$ORG/teams/$slug" '[.privacy, (.parent.slug // "")] | join("|")')"
    if [ "$atual" = "$privacidade|$pai" ]; then
      ok "time $slug existe (igual)"
    else
      aviso "time $slug existe (diferente: manter): privacidade|pai = ${atual:-?}; o Hermes criaria $privacidade|${pai:-sem pai}"
    fi
    case " ${TIMES_PLATAFORMA[*]} " in
      *" $slug "*) pendente "time $slug já existia em $ORG: confira os membros antes do setup org (CODEOWNERS, quebra-vidro com bypass do hermes-main, dono das migrações)" ;;
    esac
    continue
  fi
  args=(-X POST "orgs/$ORG/teams" -f "name=$slug" -f "privacy=$privacidade" -f "description=$descricao")
  if [ -n "$pai" ]; then
    pai_id="$(ler "orgs/$ORG/teams/$pai" '.id')"
    if [ -n "$pai_id" ]; then
      args+=(-F "parent_team_id=$pai_id")
    elif [ "$APPLY" = true ]; then
      erro "time $slug: o pai $pai não existe em $ORG"
      continue
    fi
  fi
  fazer "criar o time $slug${pai:+ (filho de $pai)}" gh api "${args[@]}"
done
info "membros não são copiados: a org nova tem outras contas. Adicione-os pela página do time."
aviso "o GitHub põe quem cria o time como maintainer: tire-se do hermes-emergencia se não for do plantão"

# --- 3. variables da org ----------------------------------------------------------------------
titulo "3. Variables da org"
[ -n "$ENGINE_REF" ] || ENGINE_REF="$(ler "orgs/$FROM/actions/variables/HERMES_ENGINE_REF" '.value')"
[ -n "$RUNNER" ] || RUNNER="$(ler "orgs/$FROM/actions/variables/HERMES_RUNNER" '.value')"
[ -n "$RUNNER" ] || RUNNER="ubuntu-latest"
declare -A VARIAVEIS=(
  [HERMES_ENGINE_REPO]="$ORG/hermes-engine"
  [HERMES_REGISTRY]="$REGISTRY"
  [HERMES_RUNNER]="$RUNNER"
)
if [ -n "$ENGINE_REF" ]; then
  VARIAVEIS[HERMES_ENGINE_REF]="$ENGINE_REF"
else
  pendente "variable HERMES_ENGINE_REF: informe --engine-ref hermes/vX.Y.Z"
fi
for nome in "${!CLIENT_IDS[@]}"; do
  if [ -n "${CLIENT_IDS[$nome]}" ]; then
    VARIAVEIS[$nome]="${CLIENT_IDS[$nome]}"
  fi
done
mapfile -t nomes < <(printf '%s\n' "${!VARIAVEIS[@]}" | sort)
for nome in "${nomes[@]}"; do
  valor="${VARIAVEIS[$nome]}"
  if ! existe "orgs/$ORG/actions/variables/$nome"; then
    fazer "criar $nome = $valor" gh variable set "$nome" --org "$ORG" --visibility all --body "$valor"
    continue
  fi
  atual="$(ler "orgs/$ORG/actions/variables/$nome" '.value')"
  if [ "$atual" = "$valor" ]; then
    ok "$nome existe (igual): $valor"
  elif [ "$SOBRESCREVER" = true ]; then
    fazer "$nome = $valor (era $atual; --sobrescrever)" \
      gh variable set "$nome" --org "$ORG" --visibility all --body "$valor"
  else
    aviso "$nome existe (diferente: manter): $atual (o Hermes usaria $valor)"
    pendente "variable da org $nome = $atual, o Hermes usaria $valor: confirme com quem a criou e rode com --sobrescrever; o hermes setup org --apply grava o valor do hermes-org.yml"
  fi
done
for nome in HERMES_GOVERNANCA_CLIENT_ID HERMES_LEITURA_CLIENT_ID HERMES_ENTREGA_CLIENT_ID; do
  if [ -n "${VARIAVEIS[$nome]:-}" ]; then
    continue
  fi
  flag="${nome#HERMES_}"
  flag="--${flag,,}"
  flag="${flag//_/-}"
  if existe "orgs/$ORG/actions/variables/$nome"; then
    ok "$nome existe (mantido)"
  else
    pendente "variable $nome: client ID da App (rode de novo com $flag <ID>)"
  fi
done
info "HERMES_GOVERNANCA_AMBIENTE e HERMES_ENTREGA_AMBIENTE quem cria é o hermes setup org, com tudo pronto"
if existe "orgs/$ORG/actions/variables/HERMES_SEM_ORG"; then
  erro "variable HERMES_SEM_ORG existe na org: apague (o Hermes ignoraria a política da org)"
fi

# --- 4. repositórios e workflows reutilizáveis ------------------------------------------------
titulo "4. Repositórios da plataforma"
for repo in "${PLATAFORMA[@]}"; do
  if ! existe "repos/$ORG/$repo"; then
    pendente "repositório $ORG/$repo ainda não existe (passo 2 do roteiro)"
    continue
  fi
  visibilidade="$(ler "repos/$ORG/$repo" '.visibility')"
  ok "$ORG/$repo ($visibilidade)"
done
if existe "repos/$ORG/hermes-engine"; then
  visibilidade="$(ler "repos/$ORG/hermes-engine" '.visibility')"
  if [ "$visibilidade" = "public" ]; then
    ok "hermes-engine público: workflows reutilizáveis e uvx sem credencial"
  else
    acesso="$(ler "repos/$ORG/hermes-engine/actions/permissions/access" '.access_level')"
    if [ "$acesso" = "organization" ] || [ "$acesso" = "enterprise" ]; then
      ok "hermes-engine: workflows reutilizáveis liberados ($acesso)"
    else
      fazer "liberar os workflows do hermes-engine para os repositórios da org" \
        gh api -X PUT "repos/$ORG/hermes-engine/actions/permissions/access" -f access_level=organization
    fi
    aviso "hermes-engine $visibilidade: os jobs instalam o engine com uvx por git+https SEM credencial;"
    aviso "  sem acesso anônimo, eles falham. Decisão aberta no roteiro (passo 0, bloqueador B1)."
  fi
fi

# --- 5. environment hermes-governanca ---------------------------------------------------------
titulo "5. Environment hermes-governanca no .github"
GOV_REPO="$ORG/.github"
if existe "repos/$GOV_REPO"; then
  padrao="$(ler "repos/$GOV_REPO" '.default_branch')"
  padrao="${padrao:-main}"
  env_path="repos/$GOV_REPO/environments/hermes-governanca"
  corpo='{"wait_timer":0,"reviewers":null,"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
  manter_env=false
  if existe "$env_path"; then
    custom="$(ler "$env_path" '.deployment_branch_policy.custom_branch_policies // false')"
    revisores="$(ler "$env_path" '[.protection_rules[]? | select(.type == "required_reviewers" or .type == "wait_timer")] | length')"
    if [ "$custom" = "true" ] && [ "${revisores:-0}" = "0" ]; then
      ok "environment hermes-governanca existe (igual)"
    elif [ "$SOBRESCREVER" = true ]; then
      fazer "corrigir hermes-governanca (só branches listadas, sem revisores nem espera; --sobrescrever)" \
        gh api -X PUT "$env_path" --input - <<<"$corpo"
    else
      manter_env=true
      aviso "environment hermes-governanca existe (diferente: manter): branches listadas=$custom, revisores/espera=${revisores:-?}"
      pendente "environment hermes-governanca do .github tem revisores, espera ou outra regra de branch: combine com os donos; o hermes setup org --apply troca do mesmo jeito (tira revisores e espera, apaga as outras regras de branch)"
    fi
  else
    fazer "criar hermes-governanca (só a $padrao, sem revisores nem espera)" \
      gh api -X PUT "$env_path" --input - <<<"$corpo"
  fi
  politicas="$(ler "$env_path/deployment-branch-policies?per_page=100" '[.branch_policies[].name] | join(",")')"
  if [ "$manter_env" = true ]; then
    info "hermes-governanca: regras de branch mantidas (${politicas:-nenhuma})"
  elif [ ",$politicas," = ",$padrao," ]; then
    ok "hermes-governanca aceita só $padrao"
  elif [[ ",$politicas," == *",$padrao,"* ]]; then
    aviso "hermes-governanca aceita também: $politicas (o setup org vai apagar as outras)"
  else
    fazer "hermes-governanca: aceitar a branch $padrao" \
      gh api -X POST "$env_path/deployment-branch-policies" -f "name=$padrao" -f type=branch
  fi
else
  pendente "environment hermes-governanca: o repositório $GOV_REPO ainda não existe"
fi

# --- 6. secrets (só nomes) --------------------------------------------------------------------
titulo "6. Secrets (só os nomes; os valores nunca são lidos)"
secret_org() {
  local nome="$1" papel="$2" como="$3"
  if existe "orgs/$ORG/actions/secrets/$nome"; then
    ok "org: $nome existe (mantido; o valor não é lido)"
  else
    pendente "secret da org $nome ($papel): $como"
  fi
}
secret_env() {
  local repo="$1" env="$2" nome="$3" como="$4"
  if ! existe "repos/$ORG/$repo"; then
    return
  fi
  if existe "repos/$ORG/$repo/environments/$env/secrets/$nome"; then
    ok "$repo env $env: $nome existe (mantido; o valor não é lido)"
  else
    pendente "$repo env $env: $nome ($como)"
  fi
}
secret_repo() {
  local repo="$1" nome="$2" como="$3"
  if ! existe "repos/$ORG/$repo"; then
    return
  fi
  if existe "repos/$ORG/$repo/actions/secrets/$nome"; then
    ok "$repo: $nome existe (mantido; o valor não é lido)"
  else
    pendente "$repo: $nome ($como)"
  fi
}
secret_org HERMES_LEITURA_CHAVE "App Hermes Leitura; obrigatória com o .github privado" \
  "gh secret set HERMES_LEITURA_CHAVE --org $ORG --visibility all < leitura.pem"
secret_org HERMES_TEAMS_WEBHOOK "avisos no Teams; opcional" \
  "gh secret set HERMES_TEAMS_WEBHOOK --org $ORG --visibility all"
secret_org HERMES_TEAMS_CANAIS "canais do Teams por repositório/target; opcional" \
  "gh secret set HERMES_TEAMS_CANAIS --org $ORG --visibility all"
secret_env .github hermes-governanca HERMES_GOVERNANCA_CHAVE \
  "gh secret set HERMES_GOVERNANCA_CHAVE --repo $ORG/.github --env hermes-governanca < governanca.pem"
secret_repo hermes-engine HERMES_FORBIDDEN_LITERALS "guard de literais do CI; lista local, fora do repo"
secret_repo hermes-portal HERMES_FORBIDDEN_LITERALS "guard de literais do CI; lista local, fora do repo"
if existe "orgs/$ORG/actions/secrets/HERMES_PAT"; then
  aviso "HERMES_PAT existe na org: é só reserva. Com as Apps prontas, use permitir_pat: false e apague-o"
else
  ok "sem HERMES_PAT (recomendado: só Apps, governanca.permitir_pat: false)"
fi
for nome in HERMES_GOVERNANCA_CHAVE HERMES_ENTREGA_CHAVE; do
  if existe "orgs/$ORG/actions/secrets/$nome"; then
    erro "$nome está na org: a chave só pode ficar no environment (apague a cópia)"
  fi
done

if [ "${#PRODUTOS[@]}" -eq 0 ]; then
  while IFS= read -r repo; do
    [ -n "$repo" ] || continue
    if existe "repos/$FROM/$repo/environments/hermes-entrega"; then
      PRODUTOS+=("$repo")
    fi
  done < <(gh repo list "$FROM" --limit 500 --no-archived --json name --jq '.[].name')
fi
info "repositórios de produto: ${PRODUTOS[*]:-(nenhum)}"
for repo in "${PRODUTOS[@]}"; do
  if ! existe "repos/$ORG/$repo"; then
    info "$repo: não está em $ORG (fica de fora ou ainda não migrou)"
    continue
  fi
  if existe "repos/$ORG/$repo/environments/hermes-entrega"; then
    secret_env "$repo" hermes-entrega HERMES_ENTREGA_CHAVE \
      "gh secret set HERMES_ENTREGA_CHAVE --repo $ORG/$repo --env hermes-entrega < entrega.pem"
  else
    pendente "$repo: environment hermes-entrega (o hermes setup org --apply cria); depois o secret HERMES_ENTREGA_CHAVE"
  fi
  if existe "repos/$ORG/$repo/actions/variables/HERMES_SEM_ORG"; then
    erro "$repo: variable HERMES_SEM_ORG existe; apague"
  fi
done

# --- 7. referências à org de origem -----------------------------------------------------------
titulo "7. Referências a $FROM nos arquivos que o Hermes lê"
varrer() {
  local repo="$1" padrao caminhos achou=false
  padrao="$(ler "repos/$ORG/$repo" '.default_branch')"
  [ -n "$padrao" ] || return 0
  mapfile -t caminhos < <(ler "repos/$ORG/$repo/git/trees/$padrao?recursive=1" \
    '.tree[] | select(.type == "blob") | .path
     | select(test("^\\.github/workflows/.*\\.ya?ml$") or test("(^|/)(hermes|hermes-org)\\.ya?ml$")
              or test("(^|/)CODEOWNERS$") or test("^mkdocs\\.yml$")
              or test("^infra/.*\\.ya?ml$") or test("^catalog-info\\.yaml$"))')
  for caminho in "${caminhos[@]}"; do
    [ -n "$caminho" ] || continue
    if gh api -H "Accept: application/vnd.github.raw" "repos/$ORG/$repo/contents/$caminho?ref=$padrao" 2>/dev/null \
      | grep -qiF "$FROM"; then
      pendente "$repo/$caminho cita $FROM"
      achou=true
    fi
  done
  if [ "$achou" = false ]; then
    ok "$repo: sem $FROM"
  fi
}
for repo in "${PLATAFORMA[@]}" "${PRODUTOS[@]}"; do
  if existe "repos/$ORG/$repo"; then
    varrer "$repo"
  fi
done
info "lista completa dos valores por org: MIGRACAO-INVENTARIO.md (fora do repo)"

# --- 8. passos manuais ------------------------------------------------------------------------
titulo "8. Passos manuais (o script não faz)"
cat <<EOF
  1. Apps (governança, leitura, entrega) na org $ORG, pelo engine:
       hermes apps criar $ORG --config hermes-org.yml --prefixo "Hermes <sufixo único>"
     O nome do App é único no GitHub inteiro: os da org $FROM já usam o prefixo padrão.
     Instale cada App só nos repositórios que o comando mostrar e confira:
       hermes apps conferir $ORG --config hermes-org.yml
     Depois rode este script de novo com --governanca-client-id/--leitura-client-id/--entrega-client-id.
  2. Chaves .pem nos lugares da seção 6 (gh secret set ... < arquivo.pem) e apague os .pem locais.
  3. Pacotes do GHCR não migram: publique de novo a hermes-liquibase (tag do engine) e dê leitura
     aos repositórios com banco (Package settings > Manage Actions access).
  4. hermes setup org $ORG --config hermes-org.yml   (simulação) e depois com --apply.
  5. Portal: GitHub App de login nova, callback https://<portal>/auth/callback, segredos NOVOS.
  6. Argo CD: repoURL e registry para $ORG; imagePullSecret com leitura no $REGISTRY.
EOF

titulo "Resumo"
if [ "${#PENDENTES[@]}" -eq 0 ]; then
  echo "  nada pendente"
else
  echo "  ${#PENDENTES[@]} pendência(s):"
  printf '   - %s\n' "${PENDENTES[@]}"
fi
if [ "$APPLY" != true ]; then
  echo "  simulação: nada mudou. Rode com --apply para executar."
fi
if [ "$ERROS" -gt 0 ]; then
  echo "  $ERROS erro(s)" >&2
  exit 1
fi
