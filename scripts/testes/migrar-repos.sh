#!/usr/bin/env bash
# Testes do scripts/migrar-repos.sh sem rede nem org de verdade: repositórios git locais
# (file://) e o gh-falso, que registra toda escrita. Confere a situação de cada destino
# (ausente, vazio, copia-nossa, existente) e que o modo mesclar nunca sobrescreve nada.
#
# Uso: scripts/testes/migrar-repos.sh
set -euo pipefail

AQUI="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$AQUI/../migrar-repos.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export FALSO_BASE="$TMP/remotos" FALSO_ESTADO="$TMP/estado" MIGRAR_GIT_BASE="file://$TMP/remotos"
export GIT_AUTHOR_NAME=teste GIT_AUTHOR_EMAIL=teste@exemplo.invalid
export GIT_COMMITTER_NAME=teste GIT_COMMITTER_EMAIL=teste@exemplo.invalid
mkdir -p "$TMP/bin" "$FALSO_ESTADO" "$FALSO_BASE/origem-teste" "$FALSO_BASE/destino-teste"
ln -s "$AQUI/gh-falso" "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"
LOG="$FALSO_ESTADO/escritas.log"
touch "$LOG"

FALHAS=0
confere() {
  local descricao="$1"
  shift
  if "$@"; then printf '  ok    %s\n' "$descricao"; else printf '  FALHA %s\n' "$descricao"; FALHAS=$((FALHAS + 1)); fi
}
contem() { grep -qF -- "$2" <<<"$1"; }
nao_contem() { ! grep -qF -- "$2" <<<"$1"; }

# Cria <org>/<repo>.git com os arquivos dados (caminho=conteúdo) num commit na branch $3.
repo_com() {
  local org="$1" repo="$2" ramo="$3" trabalho="$TMP/trabalho-$1-$2"
  shift 3
  rm -rf "$trabalho"
  git init -q -b "$ramo" "$trabalho"
  local par
  for par in "$@"; do
    mkdir -p "$trabalho/$(dirname "${par%%=*}")"
    printf '%s\n' "${par#*=}" >"$trabalho/${par%%=*}"
  done
  git -C "$trabalho" add .
  git -C "$trabalho" commit -q -m inicial
  git init -q --bare -b "$ramo" "$FALSO_BASE/$org/$repo.git"
  git -C "$trabalho" push -q "$FALSO_BASE/$org/$repo.git" "$ramo"
}
sha() { git -C "$FALSO_BASE/$1/$2.git" rev-parse "$3"; }
mostra() { git -C "$FALSO_BASE/$1/$2.git" show "$3:$4"; }

# --- origem --------------------------------------------------------------------------------------
repo_com origem-teste hermes-engine main README.md=engine
git -C "$FALSO_BASE/origem-teste/hermes-engine.git" tag hermes/v0.45.0 main
CALLER='uses: origem-teste/hermes-engine/.github/workflows/governanca.yml@hermes/v0.44.0'
repo_com origem-teste .github main \
  "hermes-org.yml=engine:
  repo: origem-teste/hermes-engine
  ref: hermes/v0.44.0
registry: ghcr.io/origem-teste" \
  ".github/workflows/hermes-governanca.yml=$CALLER" \
  "scripts/bootstrap.sh=echo origem-teste" \
  "README.md=README do Hermes" \
  "CODEOWNERS=* @origem-teste/plataforma-hermes" \
  "profile/README.md=perfil igual" \
  "docs/migracao.md=roteiro"
touch "$FALSO_ESTADO/releases-origem-teste-.github"
for r in produto-a produto-b produto-c; do
  repo_com origem-teste "$r" main "hermes.yml=engine:
  repo: origem-teste/hermes-engine
  ref: hermes/v0.44.0" "README.md=$r"
done
# produto-a: o destino recebeu o primeiro commit numa cópia anterior; a origem andou depois.
git init -q --bare -b main "$FALSO_BASE/destino-teste/produto-a.git"
git -C "$FALSO_BASE/origem-teste/produto-a.git" push -q "$FALSO_BASE/destino-teste/produto-a.git" main
( cd "$TMP/trabalho-origem-teste-produto-a" && echo mais >>README.md && git commit -qam segundo \
  && git push -q "$FALSO_BASE/origem-teste/produto-a.git" main )
# produto-b: existe vazio no destino. produto-c: não existe.
git init -q --bare -b main "$FALSO_BASE/destino-teste/produto-b.git"

# --- destino: .github com trabalho próprio (branch padrão trunk) ---------------------------------
repo_com destino-teste .github trunk \
  "README.md=README deles" \
  "CODEOWNERS=* @destino-teste/donos" \
  "profile/README.md=perfil igual" \
  ".github/workflows/ci-deles.yml=name: deles" \
  "docs=um arquivo, não diretório"
TRUNK_ANTES="$(sha destino-teste .github trunk)"

ARGS=(--org destino-teste --from origem-teste --repo .github --repo produto-a --repo produto-b --repo produto-c)

echo "== simulação"
saida="$("$SCRIPT" "${ARGS[@]}" --trocar-refs 2>&1)" || { echo "$saida"; exit 1; }
[ -z "${MOSTRAR:-}" ] || echo "$saida"   # MOSTRAR=1: mostra a simulação
confere "simulação não escreve nada" test ! -s "$LOG"
confere ".github classificado existente" contem "$saida" ".github: existente em destino-teste"
confere "produto-a classificado copia-nossa" contem "$saida" "produto-a: copia-nossa"
confere "produto-b classificado vazio" contem "$saida" "produto-b: vazio"
confere "produto-c classificado ausente" contem "$saida" "produto-c: ausente"
confere "plano lista arquivo novo" contem "$saida" "+         .github: hermes-org.yml"
confere "plano lista conflito do README" contem "$saida" "README.md existe em destino-teste com outro conteúdo"
confere "plano lista conflito do CODEOWNERS" contem "$saida" "CODEOWNERS existe em destino-teste com outro conteúdo"
confere "diretório docs x arquivo docs é conflito" contem "$saida" "docs/migracao.md existe em destino-teste"
confere "perfil igual não é conflito" nao_contem "$saida" "profile/README.md existe"
confere "simulação mostra o PR de adoção" contem "$saida" "faria     .github: PR hermes/adocao → trunk"
confere "aviso de governança do .github" contem "$saida" "fora de governanca.repositorios"

echo "== aplicar"
saida="$("$SCRIPT" "${ARGS[@]}" --trocar-refs --apply 2>&1)" || { echo "$saida"; exit 1; }
escritas="$(cat "$LOG")"
confere ".github: branch padrão intocada" test "$(sha destino-teste .github trunk)" = "$TRUNK_ANTES"
confere ".github: nenhuma troca de configuração" nao_contem "$escritas" "repos/destino-teste/.github "
confere ".github: Actions não mexidas" nao_contem "$escritas" "repos/destino-teste/.github/actions"
confere ".github: nenhuma Release" nao_contem "$escritas" "release create v1.0.0 -R destino-teste/.github"
confere ".github: sem branch main da origem" test -z "$(git -C "$FALSO_BASE/destino-teste/.github.git" ls-remote --heads . main)"
confere ".github: PR de adoção para trunk" contem "$escritas" "pr create -R destino-teste/.github --base trunk --head hermes/adocao"
# shellcheck disable=SC2016 # crases do Markdown
confere "corpo do PR lista o conflito" grep -qF -- '- `CODEOWNERS`: una as regras' "$FALSO_ESTADO/corpo-destino-teste_.github.md"
[ -z "${MOSTRAR:-}" ] || cat "$FALSO_ESTADO/corpo-destino-teste_.github.md"
confere "adoção: README deles mantido" test "$(mostra destino-teste .github hermes/adocao README.md)" = "README deles"
confere "adoção: CODEOWNERS deles mantido" test "$(mostra destino-teste .github hermes/adocao CODEOWNERS)" = "* @destino-teste/donos"
confere "adoção: hermes-org.yml com o engine novo" contem "$(mostra destino-teste .github hermes/adocao hermes-org.yml)" "repo: destino-teste/hermes-engine"
confere "adoção: hermes-org.yml na versão nova" contem "$(mostra destino-teste .github hermes/adocao hermes-org.yml)" "ref: hermes/v0.45.0"
confere "adoção: caller com org e versão novas" contem "$(mostra destino-teste .github hermes/adocao .github/workflows/hermes-governanca.yml)" "destino-teste/hermes-engine/.github/workflows/governanca.yml@hermes/v0.45.0"
confere "adoção: só um commit sobre trunk" test "$(git -C "$FALSO_BASE/destino-teste/.github.git" rev-list --count trunk..hermes/adocao)" = 1
confere "adoção: commit só acrescenta" test -z "$(git -C "$FALSO_BASE/destino-teste/.github.git" diff --diff-filter=MDRT --name-only trunk hermes/adocao)"
confere "produto-a: completou a cópia" test "$(sha destino-teste produto-a main)" = "$(sha origem-teste produto-a main)"
confere "produto-a: Actions voltam como estavam" contem "$escritas" "PUT repos/destino-teste/produto-a/actions/permissions -F enabled=true -f allowed_actions=selected"
confere "produto-b: copiado" test "$(sha destino-teste produto-b main)" = "$(sha origem-teste produto-b main)"
confere "produto-c: criado" contem "$escritas" "POST orgs/destino-teste/repos -f name=produto-c"
confere "produto-c: copiado" test "$(sha destino-teste produto-c main)" = "$(sha origem-teste produto-c main)"
confere "produto-a: PR de referências" contem "$escritas" "pr create -R destino-teste/produto-a --head chore/migracao-org-destino-teste"
confere "nada de force" nao_contem "$escritas" "force"

echo "== aplicar de novo (idempotente)"
: >"$LOG"
saida="$("$SCRIPT" "${ARGS[@]}" --trocar-refs --apply 2>&1)" || { echo "$saida"; exit 1; }
confere ".github: PR de adoção já aberto" contem "$saida" ".github: PR de adoção já aberto"
confere "produto-a agora igual à origem" contem "$saida" "produto-a: branches e tags iguais à origem"
confere "segunda rodada não abre PR" nao_contem "$(cat "$LOG")" "pr create"

echo
if [ "$FALHAS" -gt 0 ]; then echo "$FALHAS falha(s)"; exit 1; fi
echo "todos os testes passaram"
