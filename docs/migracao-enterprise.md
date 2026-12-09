# Migração do Hermes para a org Enterprise

Roteiro para levar a plataforma Hermes da org sandbox de hoje (`ORG_ANTIGA`, plano Free, repositórios
públicos) para uma org do **GitHub Enterprise Cloud** com GHAS. Neste texto a org nova se chama
`NOVA_ORG`; troque pelo nome real.

- Lista dos valores que mudam de org para org (nomes, URLs, registry, IDs): `MIGRACAO-INVENTARIO.md`
  (na pasta de trabalho, fora dos repositórios). Este roteiro diz **o que fazer e em que ordem**; o
  inventário diz **onde está cada valor**.
- Scripts de apoio no repositório `.github` (os dois simulam por padrão; `--apply` executa):
  `scripts/bootstrap-enterprise.sh` prepara a org (seções 1, 5 e 6) e `scripts/migrar-repos.sh`
  leva os repositórios e abre os PRs de referências (seção 2). Nenhum dos dois sobrescreve o que
  a org de destino já tem (seção 2, *Org de destino que já tem repositórios*). Testes sem rede:
  `scripts/testes/migrar-repos.sh`.
- Base: engine `hermes/v0.46.3` (`hermes setup org` não destrutivo). Se uma versão nova sair antes da migração, use a mais nova.

Legenda: `[ ]` a fazer · **(decisão)** alguém precisa escolher antes · **(manual)** não tem API.

---

## 0. Antes de começar: bloqueadores e decisões

Resolva estes itens antes do passo 1. Os dois primeiros quebram o CI se forem ignorados.

- [x] **B1. Engine privado ou interno — resolvido no engine v0.43.4.** Os jobs não usam mais
  `uvx --from git+https` anônimo: cada job faz checkout do engine (commit do workflow) em
  `.hermes-engine`, com o token da App Hermes Leitura (só Contents: read do engine) ou, sem ela, o
  `GITHUB_TOKEN`, e roda `uvx --from ./.hermes-engine`. O `hermes-engine` pode ficar **interno**.
  Com ele interno ou privado, configure:
  1. App Hermes Leitura instalada no `.github` **e no `hermes-engine`** (`hermes apps conferir`
     avisa se faltar); `HERMES_LEITURA_CLIENT_ID` (variable) e `HERMES_LEITURA_CHAVE` (secret) na
     org, visíveis aos repositórios do Hermes e ao `.github`.
  2. No `hermes-engine`: *Settings → Actions → General → Access: Accessible from repositories in
     the organization* (os workflows reutilizáveis).
  3. Callers repassando `HERMES_LEITURA_CHAVE`, inclusive o `hermes-governanca` do `.github`
     (template do engine v0.43.4). O `hermes-bump` do `.github` faz checkout do engine com o token
     da App Governança (instalada no engine).
  4. Ícone dos PRs: `identidade.icone` com URL acessível, ou `icone: ""` (sem ícone).
  5. Devs que rodam o `make` dos repositórios do `hermes novo` ou instalam o CLI:
     `gh auth login && gh auth setup-git` uma vez.

  Ainda pede repositório público: nada do Hermes. Só o exemplo local `examples/cluster-local`
  (Argo CD sem credenciais) e o pacote `hermes-liquibase`, que nasce privado (dar acesso, ver §1).
- [ ] **B2. "Exigir SHA completo" nas Actions (decisão).** Os callers usam a **tag**
  (`uses: NOVA_ORG/hermes-engine/.github/workflows/ci.yml@hermes/vX.Y.Z`), de propósito: a
  identidade da assinatura das imagens contém a tag (ADR 0027). Se a org ou a Enterprise ligar
  "Require actions to be pinned to a full-length commit SHA", confirme que o workflow reutilizável
  da própria org fica de fora; se não ficar, **não ligue** essa opção (a regra GOV-ACT-002 das
  `hermes-politicas` já aceita reutilizável da própria org em tag protegida).
- [x] **D1. Quais repositórios vão — decidido: todos os não arquivados** (plataforma e produtos,
  `migrar-repos.sh --todos`). Visibilidade:

  | Repositório | Vai? | Visibilidade na org nova |
  |---|---|---|
  | `hermes-engine` | sim | interna (B1, engine v0.43.4+) |
  | `.github` | sim | **interna** (exige a App Leitura) |
  | `hermes-portal` | sim | interna |
  | `hermes-docs` | sim | interna (Pages privado) |
  | `hermes-politicas` | sim | interna |
  | `sandbox-single`, `tutorial-validacao` | sim, como canários do anel 0 | interna |
  | produtos (`demo-varejo-loja`, `demo-teste-novo` e os demais) | sim, com as imagens implantadas (`--copiar-imagens`) | interna |
  | arquivados (`hermes`, `hermes-sandbox`, `org-governance`) | não | — |

- [ ] **D2. Registry alcançável pelo cluster (decisão).** GHCR da org nova (`ghcr.io/nova_org`,
  sempre minúsculo) ou um registry interno com espelho. Define `registry` no `hermes-org.yml`, a
  variable `HERMES_REGISTRY` e o `imagePullSecret` do cluster.
- [ ] **D3. Retorno do Argo CD (decisão, ADR 0031).** O CD posta os GitHub Deployments e o
  `implantacao.confirmar: true` é ligado (passo a passo na seção 9). Caminho preferido: uma GitHub
  App do CD com **Deployments: Read and write**; reserva: o relay com token (engine v0.46.3,
  token de conta de serviço). Sem isso, fica `implantacao.confirmar: false` e a entrega promove
  adiante mesmo com o sync de dev falhando.
- [x] **D4. Primeiro commit do repositório criado pelo portal — resolvido no engine v0.46.1.** O
  `hermes novo` cria o repo com `auto_init` e o conteúdo entra num commit normal por cima do
  `Initial commit`, sem force push: funciona com ruleset de org que bloqueia force push.
- [ ] **D5. Nomes dos times e das Apps (decisão).** Nomes reais dos times (seção 4) e o prefixo das
  Apps: o nome de uma App é único no GitHub inteiro, e "Hermes Governanca" pode já existir.

---

## 1. Pré-requisitos na org Enterprise

Quem faz: owner da `NOVA_ORG` (e, para políticas da Enterprise, um admin da Enterprise).

- [ ] **GHAS / Secret Protection e Code Security** liberados para a org (licença da Enterprise).
  Settings → Code security → Configurations: aplique uma configuração com secret scanning,
  **push protection**, Dependabot alerts e security updates **para repositórios novos e
  existentes**. O `hermes setup org` liga secret scanning + push protection em cada repo governado
  (GOV-SEC-001); com GHAS isso passa a valer também em repo privado.
- [ ] **Actions → General (org)**:
  - [ ] Actions habilitadas para todos os repositórios (ou para os selecionados da plataforma e
    dos produtos).
  - [ ] Ações permitidas: as da org + `actions/*`, `docker/*`, `astral-sh/setup-uv`,
    `sigstore/cosign-installer`, `hashicorp/setup-terraform` (todas fixadas por SHA nos
    workflows). Se a Enterprise usar lista fechada, inclua essas.
  - [ ] **Workflow permissions: Read repository contents** (só leitura; os workflows pedem o que
    precisam). "Allow GitHub Actions to create and approve pull requests" pode ficar **desligado**:
    os PRs do Hermes são abertos pelas Apps.
  - [ ] B2 resolvido (pinagem por SHA).
- [ ] **Workflows reutilizáveis da própria org**: se o `hermes-engine` for privado/interno,
  `hermes-engine` → Settings → Actions → General → Access → "Accessible from repositories in the
  organization". O script faz isso (`PUT /repos/NOVA_ORG/hermes-engine/actions/permissions/access`).
- [ ] **Runners**: `ubuntu-latest` hospedado serve. Com runner próprio, ele precisa de Docker
  (o Dagger sobe contêineres), saída para `ghcr.io`, `registry.dagger.io`, PyPI e GitHub; ajuste
  `runner` no `hermes-org.yml`.
- [ ] **Packages (GHCR)**: Settings → Packages → permitir criar pacotes **privados e internos**
  (o engine fica interno desde a v0.43.4; ver B1).
- [ ] **Visibilidade padrão interna**: Settings → Member privileges → criação de repositório só
  privado/interno; membros sem criar repo público. O portal cria repos privados ou internos.
- [ ] **Merge queue**: disponível em repo privado no Enterprise Cloud. O `hermes-org.yml` já pede
  `fila_de_merge: true`; o `setup org` põe a regra no ruleset.
- [ ] **Rulesets da org/Enterprise**: confira se já existe ruleset da Enterprise na branch padrão
  (pode conflitar com o `hermes-main` do Hermes ou bloquear D4). O bypass do Hermes é só do time de
  quebra-vidro.
- [ ] **SSO/SAML**: se a org usa SAML, autorize o PAT/`gh` de quem roda os comandos
  (`gh auth refresh -h github.com -s admin:org,repo,workflow` e "Configure SSO" no token).
- [ ] **EMU?** Se a Enterprise usar *Enterprise Managed Users*, contas pessoais não entram e
  **transferência de repositório de fora para dentro não é permitida** (reforça o passo 2 por
  push).

---

## 2. Levar os repositórios

### Transferência (`/transfer`) contra push dos refs

| | Transferir (`gh api -X POST repos/ORG_ANTIGA/R/transfer -f new_owner=NOVA_ORG`) | Repo novo + push de branches e tags |
|---|---|---|
| Tags (`hermes/v*`) | vão | vão (push explícito de `refs/tags/*`) |
| Issues, PRs, Releases, wiki | vão | **não** (Releases recriadas a partir das tags; issues e PRs ficam no sandbox) |
| Secrets, variables, environments | não conte com eles (recrie) | não vão |
| Pacotes do GHCR | **não vão** | **não vão** |
| Redirecionamento de URL | sim (git e web) | não |
| Funciona com EMU | **não** | sim |
| Exige ser owner nas duas orgs | sim | não (só criar repo na nova) |
| O sandbox continua de pé para rollback | **não** (o repo sai de lá) | **sim** |
| Histórico de PR com logins do sandbox | vem junto | fica no sandbox |

**Recomendação: repo novo + push dos refs.** Mantém o sandbox intacto como volta atrás, funciona com
ou sem EMU, não arrasta issues/PRs de teste e deixa a visibilidade certa desde o início. O que se
perde (Releases) se recria a partir das tags.

> No `--mirror` puro, o GitHub recusa `refs/pull/*` (somente leitura) e o push tem semântica de
> force. Use o push explícito abaixo: só branches e tags, sem `+`, sem force.

**Com o script** (faz os passos abaixo em todos os repositórios, sem force; desde o engine
v0.44.0 a imagem é `<registry>/<repositório>/<target>`, então o mesmo ID de target em dois
repositórios não colide). Sem `--apply` ele só simula e não escreve nada em nenhuma das orgs.

| Opção | O que faz |
|---|---|
| `--todos` | Todos os repositórios não arquivados da origem: plataforma **e produtos**. Mostra quais são plataforma (`hermes-engine`, `.github`, `hermes-portal`, `hermes-docs`, `hermes-politicas`) e quais são produto, e copia a plataforma primeiro. Sem `--todos` nem `--repo`, só a plataforma; `--repo R` (repetível) escolhe |
| `--engine-ref hermes/vX.Y.Z` | Versão do engine que os repositórios copiados passam a usar (padrão: a tag `hermes/v*` mais nova do `hermes-engine` da origem). Recusa versão antes da v0.44.0 |
| `--registry R` | Registry da org nova (padrão: `ghcr.io/<nova_org>`) |
| `--copiar-imagens` | Copia cada digest implantado (overlays de todos os ambientes, aplicação e `-banco`) para `<registry novo>/<repositório>/<target>@<mesmo digest>` e a `imagem_base` do Liquibase (mesma etiqueta). Usa `crane`, `oras`, `docker buildx imagetools` ou `skopeo`, o primeiro que achar, e confere o digest depois da cópia |
| `--trocar-refs` | Abre em cada repositório o PR `chore: referências da org NOVA_ORG` (abaixo) |
| `--apply` | Executa |

**Ordem para levar tudo** (plataforma e produtos):

1. **Pré-voo, com a origem ainda viva:**
   `scripts/migrar-repos.sh --org NOVA_ORG --from ORG_ANTIGA --todos --copiar-imagens --trocar-refs`
   (simulação). Na seção 4 do script, a **situação de cada repositório no destino** (`ausente`,
   `vazio`, `copia-nossa` ou `existente`): se algum for `existente` (o `.github` de uma org em uso,
   por exemplo), leia antes [Org de destino que já tem repositórios](#org-de-destino-que-já-tem-repositórios-ex-github).
   Leia as pendências da seção 3 do script, *o que fica na origem*:
   - **PRs abertos.** PRs não viajam (só a branch). Faça o merge ou feche os do Hermes
     (`hermes/promover-*`, `hermes/candidata-*`, `hermes/hotfix-*`, `hermes/rollback-*`,
     `hermes/bump-*`) antes de copiar: na org nova o Hermes abre a promoção de novo. Os do
     Dependabot ele mesmo reabre.
   - **Issues com etiqueta `hermes*`** (pedido de repositório novo no `.github`, segurar anel):
     resolva antes ou recrie na org nova.
   - **Environments** e as regras deles: o `hermes setup org` recria os do Hermes; regras,
     variables e secrets de environment que não são do Hermes, à mão.
   - **Histórico de deployments:** não viaja; as métricas DORA recomeçam do zero.
   - **Alertas** do Dependabot, code scanning e secret scanning: não viajam; o GHAS da org nova
     varre de novo. Justificativas de alertas dispensados: anote antes.
   - **Webhooks, deploy keys e GitHub Pages:** recrie no destino (o secret do webhook e a chave
     privada não saem do GitHub; o endereço do Pages muda).
   - **Variables e secrets do repositório** (seção 6 do script): recrie à mão; secret nunca é lido.
   - **Versão do engine de cada repositório** (seção 2): antes da v0.43.4 o engine é instalado por
     `git+https` anônimo e quebra com engine privado; antes da v0.44.0 a imagem tem o nome antigo.
     O PR de referências leva todos para a `--engine-ref`, então nenhum produto chega na org nova
     numa versão que quebra.
2. **Congele a origem.** Avise os times: sem merge, promoção nem bump na `ORG_ANTIGA` da cópia até
   o merge dos PRs de referências. O que entrar na origem depois da cópia não vai (rodar de novo
   acrescenta o que falta, sem force; divergência aparece como erro).
3. `bootstrap-enterprise.sh --apply` (seções 1, 5 e 6), se ainda não rodou.
4. **Copie:** `scripts/migrar-repos.sh --org NOVA_ORG --from ORG_ANTIGA --todos --copiar-imagens --apply`
   (precisa de login nos dois registries: `crane auth login ghcr.io`, `docker login` ou equivalente).
5. Passo 6 deste roteiro (`hermes setup org --apply`): ruleset, fila de merge e environments.
6. **PRs de referências:** `scripts/migrar-repos.sh --org NOVA_ORG --from ORG_ANTIGA --todos --trocar-refs --apply`.
   Cada PR troca:
   - a org nos callers (`uses:`), `engine.repo`, `CODEOWNERS`, aprovadores `org*time`, endereço do
     Pages e o registry (`imagem_base`, textos);
   - a **versão do engine** para a `--engine-ref`: `uses: NOVA_ORG/hermes-engine/...@hermes/vX`,
     `engine-ref:`, `engine.ref` do `hermes.yml` e do `hermes-org.yml` e o `uvx` do `Makefile`;
   - os **overlays** (`infra/kubernetes/kustomize/<target>/overlays/<ambiente>/kustomization.yaml`):
     cada entrada de `images:` mantém o `name` (a chave que a base usa) e ganha
     `newName: <registry novo>/<repositório>/<target>` (ou `-banco`) com o **mesmo digest**,
     exatamente como a promoção do engine v0.44+ grava (ADR 0039). O `hermes-origem.yaml` passa a
     registrar a imagem nova. A base, o `banco.yaml`, as candidatas (`infra/releases/`), os
     hotfixes (`.hermes/`), CHANGELOG e ADRs ficam como estão.
7. Merge dos PRs: plataforma primeiro (`.github`), depois os produtos. Siga as seções 3 a 10.

**Imagens copiadas e assinaturas.** A cópia leva o manifesto e as camadas, não as assinaturas nem
as atestações (cosign): elas estão presas à identidade do workflow da org antiga e não valeriam na
nova. Enquanto isso, o Argo CD do cluster novo roda os digests copiados (o digest é o mesmo); a
próxima promoção de cada produto precisa de um build novo na `main` da org nova, que assina com a
identidade nova.

**À mão**, para cada repositório que vai (D1) e está `ausente` ou `vazio` no destino (nunca num
`existente`: lá é o modo mesclar), troque `R` e a visibilidade:

- [ ] Crie o repo vazio, sem README:

  ```bash
  gh repo create NOVA_ORG/R --internal --disable-wiki
  ```

- [ ] **Antes do push**, desligue Actions no repo novo (evita disparos de `push` na branch
  padrão durante a cópia): `gh api -X PUT repos/NOVA_ORG/R/actions/permissions -F enabled=false`.
- [ ] Copie branches e tags:

  ```bash
  git clone --bare https://github.com/ORG_ANTIGA/R.git R.git
  cd R.git
  git push https://github.com/NOVA_ORG/R.git 'refs/heads/*:refs/heads/*' 'refs/tags/*:refs/tags/*'
  ```

- [ ] Confira que nada se perdeu:

  ```bash
  diff <(git ls-remote --tags https://github.com/ORG_ANTIGA/R.git | sort) \
       <(git ls-remote --tags https://github.com/NOVA_ORG/R.git | sort) && echo "tags iguais"
  ```

- [ ] Default branch = `main`; religue Actions: `gh api -X PUT repos/NOVA_ORG/R/actions/permissions -F enabled=true`.
  (O script guarda como as Actions estavam e volta igual: desligadas continuam desligadas e a
  lista de ações permitidas fica.)
- [ ] **Releases do engine** (só o `hermes-engine` tem Releases; elas não têm anexos). Recrie com o
  mesmo texto; o `--verify-tag` garante que a tag já existe:

  ```bash
  for tag in $(gh release list -R ORG_ANTIGA/hermes-engine --limit 100 --json tagName --jq '.[].tagName' | tac); do
    gh release view "$tag" -R ORG_ANTIGA/hermes-engine --json body --jq .body > /tmp/notas.md
    gh release create "$tag" -R NOVA_ORG/hermes-engine --verify-tag --title "$tag" --notes-file /tmp/notas.md --latest=false
  done
  gh release edit hermes/v0.46.3 -R NOVA_ORG/hermes-engine --latest
  ```

  A data da Release conta como o dia da versão nos anéis: a recriada fica com a data de hoje,
  o que só adianta o anel 0 (inofensivo).
- [ ] Trocar as referências à org antiga (callers `uses:`, `engine.repo`, `registry`, CODEOWNERS,
  `mkdocs.yml`, `imagem_base`, versão do engine, overlays do Kustomize com `newName`). A lista
  completa está no `MIGRACAO-INVENTARIO.md`; a seção 7 do script (`--trocar-refs`) faz o PR e
  mostra o que sobrou em cada repo. Faça por PR em cada repo, depois do passo 6 (com o ruleset já
  no lugar).
- [ ] Marque os repos do sandbox como **somente leitura** só depois do passo 10 (não arquive antes:
  são o rollback).

### Org de destino que já tem repositórios (ex.: `.github`)

Uma org Enterprise em uso quase sempre já tem o `.github` (README do perfil em `profile/README.md`,
workflow templates, templates de issue e PR, `CODEOWNERS`, workflows próprios, rulesets) e pode ter
outros repositórios com o mesmo nome dos nossos. **Nada disso pode ser apagado nem sobrescrito.**

**Pré-checagem** (antes de qualquer `--apply`, só lê):

- [ ] `scripts/migrar-repos.sh --org NOVA_ORG --from ORG_ANTIGA --todos` e leia a seção 4. Cada
  repositório aparece com a situação no destino:

  | Situação | Quer dizer | O que o script faz |
  |---|---|---|
  | `ausente` | não existe | cria e copia branches, tags e Releases |
  | `vazio` | existe sem nenhum commit | copia |
  | `copia-nossa` | todos os commits do destino vieram da origem (cópia anterior; branches `hermes/*` e `chore/migracao-org-*` não contam) | completa a cópia (push sem force) |
  | `existente` | tem commits que não vieram da origem | **modo mesclar** (abaixo) |

- [ ] Para cada `existente`, mostre o plano aos donos do repositório (arquivos novos e conflitos)
  e combine o `--apply` com eles.
- [ ] Veja o que a org já tem com o mesmo nome que o Hermes usa:
  `scripts/bootstrap-enterprise.sh --org NOVA_ORG --from ORG_ANTIGA` (simulação) mostra
  `existe (igual)` ou `existe (diferente: manter)` para as variables da org, os times e o
  environment `hermes-governanca`. Rulesets do `.github`:
  `gh api repos/NOVA_ORG/.github/rulesets --jq '.[].name'`.

**Modo mesclar** (repositório `existente`):

- **Nunca**: push de branches ou tags da origem, troca da branch padrão, liga/desliga das Actions,
  outra configuração do repositório, Releases. Variables e secrets do repositório: o script não
  grava nenhum (só lista); se já existem no destino, a pendência diz para manter os de lá.
- **Faz**: clona a branch padrão do destino, cria a branch `hermes/adocao` e acrescenta os
  arquivos da branch padrão da origem que **não existem** no mesmo caminho do destino, já com as
  trocas do `--trocar-refs` (org, registry, versão do engine, overlays). No `.github` isso é o
  `hermes-org.yml`, os `.github/workflows/hermes-*.yml`, os `scripts/` e este roteiro.
  - arquivo igual: pula;
  - arquivo com outro conteúdo (ou um caminho em que o destino tem arquivo no lugar de pasta):
    **conflito**. Não é tocado: aparece no corpo do PR e nas pendências com uma dica
    (`CODEOWNERS` e `README`: una à mão; `hermes-org.yml`: una antes do `setup org`; workflow com o
    mesmo nome; arquivos da comunidade como `profile/`, templates de issue e PR: fica o deles);
  - submódulo: não vai (pendência).
- Abre **um** PR, `chore: adoção do Hermes na org NOVA_ORG`, na branch padrão deles (só com
  `--apply`). PR já aberto: não reescreve a branch. Branch `hermes/adocao` sem PR: para com erro.
- O `--trocar-refs` pula esses repositórios: as trocas já vão no PR de adoção, só nos arquivos
  novos. Os arquivos que já eram do destino ficam como estão.
- Os conflitos se resolvem à mão, num PR à parte, com os donos. No `.github`, por exemplo: o
  `CODEOWNERS` e o `profile/README.md` deles ficam; acrescente as linhas que o Hermes precisar.
- `--copiar-imagens` nunca grava por cima de uma etiqueta que já existe no registry novo com
  outro digest (vira pendência).
- Depois do merge do PR de referências de um repositório copiado, a branch padrão no destino tem
  um commit que a origem não tem: rodar o script de novo mostra esse repositório como `existente`,
  e o modo mesclar não acha nada a fazer. É esperado.

**`.github` que já existia: o que o `hermes setup org` faz nele** (engine **v0.46.0** ou mais
novo: não apaga nem sobrescreve o que não criou; o workflow `hermes-governanca` reaplica todo dia e
a cada mudança no `hermes-org.yml`). Rode sempre a simulação antes (`hermes setup org NOVA_ORG
--config hermes-org.yml`, sem `--apply`): cada escrita aparece com o antes → depois, e o mesmo vai
para o resumo do job `hermes-governanca`.

| O que o `hermes setup org --apply` faz | Onde | Numa org em uso (v0.46.0) |
|---|---|---|
| Propõe `hermes-org.yml`, `.github/workflows/hermes-governanca.yml` e `hermes-novo-repo.yml` | `.github` | **Sempre por PR**, nunca direto na branch padrão (só um `.github` vazio recebe direto). Arquivo no mesmo caminho que **não foi gerado pelo Hermes** (workflow sem `# Gerado por hermes setup org` na 1ª linha; `hermes-org.yml` inválido) **não é tocado**: vira `pendente`, "mescle à mão". A branch `hermes/governanca` nunca é forçada: PR com commit de outra pessoa não é tocado e o Hermes abre outro em `hermes/governanca-<sha7>` |
| Ruleset `hermes-org`: PR obrigatório com `aprovacoes_minimas`, code owners (com `code_owners: true`), sem force push, sem apagar a branch, histórico linear | `.github` | **Opcional**: `governanca.ruleset_org: false` deixa a proteção do `.github` com a org (padrão `true`). Ruleset de outro nome nunca é tocado |
| Environment `hermes-governanca`: só as branches listadas | `.github` | Revisores e espera que já existam **ficam** (o plano avisa: travam a automação; um admin os tira). Só apaga regra de branch que o Hermes cria (branch padrão, `release/*`, `release/*/*`); as outras (e as de tag) ficam e viram `pendente` |
| Etiquetas do pedido de repositório | `.github` | Só cria as que faltam |
| Variables da org `HERMES_ENGINE_REPO`, `HERMES_ENGINE_REF`, `HERMES_REGISTRY`, `HERMES_RUNNER` | org | Converge para o `hermes-org.yml` (é a fonte dos nomes `HERMES_*`), mostrando o valor antigo → novo |
| Variables `HERMES_GOVERNANCA_AMBIENTE` e `HERMES_ENTREGA_AMBIENTE` | repositório | Converge (nomes do Hermes), com antigo → novo |
| Opções de merge: só squash (sem merge commit nem rebase), apagar a branch no merge, auto-merge, título e corpo do PR no squash | cada repo de `governanca.repositorios` (opt-in) | **Sobrescreve as configurações do repositório**; o plano mostra cada opção antiga → nova |
| Ruleset `hermes-main` com o check obrigatório `Hermes CI` (e fila de merge); ruleset das linhas `release/**`, se ligadas | idem | Repositório sem o CI do Hermes não faz mais merge. Mesmo nome: substituído (o plano diz os campos divergentes) |
| Secret scanning + push protection | idem | Liga (licença GHAS em repositório privado) |
| Environments do ciclo (`dev`, `homolog`, `prod`); `hermes-entrega` | idem | Os do ciclo só são criados se faltam; o `hermes-entrega` segue a regra do `hermes-governanca` (revisores e regras alheias ficam) |
| Ruleset `hermes-tags` | `hermes-engine` | Só as tags `hermes/v*` |

Por isso, numa org em uso:

- [ ] Use o engine **v0.46.0 ou mais novo** no `hermes-org.yml` (`engine.ref`) e no comando.
- [ ] **Não ponha o `.github`** (nem outro repositório `existente`) em `governanca.repositorios`
  sem o acordo dos donos: ficaria só com squash e com o `hermes-main`, que exige o `Hermes CI`.
- [ ] Rode o `hermes setup org --apply` depois do merge do PR de adoção do `.github`; os
  `pendente` "mescle à mão" dizem o que unir com os donos.
- [ ] Decida com os donos do `.github` o ruleset `hermes-org`: se a org já protege a branch, use
  `governanca.ruleset_org: false`. Com `code_owners: true`, combine o efeito do `CODEOWNERS` deles.
- [ ] Revisores ou espera nos environments `hermes-governanca`/`hermes-entrega` travam a
  automação: um admin precisa removê-los (o Hermes só avisa).
- [ ] Times com o mesmo nome dos do Hermes (`plataforma-hermes`, `hermes-emergencia`,
  `banco-de-dados`) que já existiam: confira os membros. Quem está no `hermes-emergencia` ganha o
  bypass do `hermes-main`.
- [ ] Variable da org com o mesmo nome e outro valor: o bootstrap mantém a de lá e lista; o
  `setup org` converge para a do `hermes-org.yml` e mostra o antigo → novo na simulação. Decida
  antes qual vale.

Resolvido no engine v0.46.0 (antes eram pendências): arquivo do `.github` sempre por PR e nunca
por cima de arquivo que o Hermes não gerou; branch do PR nunca forçada; ruleset `hermes-org`
opcional; regras de branch e de tag e revisores dos environments que o Hermes não criou mantidos;
antes → depois de cada escrita na simulação e no resumo da governança. Continua sem confirmação
interativa: as opções de merge dos repositórios de `governanca.repositorios` (opt-in) convergem.

### Pacotes (GHCR não migra)

- [ ] **hermes-liquibase** (base das imagens de migração de banco). Push de várias tags de uma vez
  não dispara workflow (o GitHub ignora o evento com mais de 3 tags), então publique à mão a partir
  da tag:

  ```bash
  gh workflow run hermes-liquibase.yml -R NOVA_ORG/hermes-engine --ref hermes/v0.46.3
  ```

  Confira se saiu `ghcr.io/nova_org/hermes-liquibase:0.43.2` (além de `sha-<sha7>`). Se o
  `workflow_dispatch` não gerar a etiqueta da versão, copie a etiqueta para o mesmo digest com
  `crane tag ghcr.io/nova_org/hermes-liquibase@sha256:<digest> 0.43.2`.
- [ ] Pacote `hermes-liquibase` → Package settings → **Manage Actions access**: dê leitura a cada
  repositório com banco (ou visibilidade interna + acesso pelos repos). O cluster precisa de leitura
  também (seção 9).
- [ ] Imagens de produto **implantadas** (`<repositório>/<target>` e `<repositório>/<target>-banco`
  dos overlays): `migrar-repos.sh --copiar-imagens --apply` copia cada digest para o nome novo,
  com o mesmo digest, e a `imagem_base` do Liquibase com a mesma etiqueta. As assinaturas e
  atestações **não** vão (apontam para o workflow do engine do sandbox e não valem na org nova):
  o cluster novo roda os digests copiados, e cada produto faz um push novo na `main` (build +
  assinatura na org nova) antes da primeira promoção. No GHCR, dê leitura de cada pacote copiado
  ao repositório (*Manage Actions access*) e ao token do cluster.
- [ ] Imagens de terceiros (Liquibase, Node, distroless, .NET) vêm de registries públicos fixadas
  por digest; só mudam se a empresa exigir espelho (D2).
- [ ] Portal: publique a imagem do portal no registry escolhido (`docker build` do `hermes-portal`).

---

## 3. GitHub Apps

Três Apps, cada uma com o mínimo (ADR 0027; `src/hermes/domain/github_apps.py` é a fonte). O
`hermes apps criar` monta o manifesto com estas permissões; não crie à mão se puder evitar.

| App | Permissões (exatas, do código) | Instalar em | Chave | Client ID |
|---|---|---|---|---|
| **Governança** | Repositório: Actions **read**, Administration **write**, Contents **write**, Environments **read**, Metadata **read**, Pull requests **write**, Secrets **read**, Variables (actions_variables) **write**, Workflows **write**. Org: Variables (organization_actions_variables) **write**, Secrets (organization_secrets) **read** | `.github`, `hermes-engine` e todos os repos de `governanca.repositorios` | secret `HERMES_GOVERNANCA_CHAVE` **só** no environment `hermes-governanca` do `.github` | variable da org `HERMES_GOVERNANCA_CLIENT_ID` |
| **Leitura** | Contents **read**, Metadata **read**, Org: Members **read** | `.github` e `hermes-engine` (B1) | secret **da org** `HERMES_LEITURA_CHAVE` | variable da org `HERMES_LEITURA_CLIENT_ID` |
| **Entrega** | Contents **write**, Pull requests **write**, Metadata **read**, Org: Members **read** | só repos de produto (**nunca** engine nem `.github`) | secret `HERMES_ENTREGA_CHAVE` no environment `hermes-entrega` de **cada** repo de produto | variable da org `HERMES_ENTREGA_CLIENT_ID` |

Todas privadas, sem webhook e sem eventos. Para quê serve cada permissão:
`hermes-engine/docs/referencia/apps.md`.

- [ ] Atualize o `hermes-org.yml` da org nova (seção 4) antes: o `hermes apps` lê dele a lista de
  repositórios.
- [ ] Crie (**manual**: o GitHub pede uma confirmação no navegador por App):

  ```bash
  gh auth setup-git   # engine interno: o git usa o login do gh
  uvx --from "git+https://github.com/NOVA_ORG/hermes-engine@hermes/v0.46.3" \
    hermes apps criar NOVA_ORG --config hermes-org.yml --prefixo "Hermes NOVA_ORG"
  ```

  As chaves ficam em `~/.hermes-apps/NOVA_ORG/` (0600) e nunca aparecem na tela.
- [ ] Instale cada App **só nos repositórios selecionados** que o comando mostrar
  (**manual**, uma confirmação por App).
- [ ] `hermes apps conferir NOVA_ORG --config hermes-org.yml` → `✓ permissões e repositórios dos
  Apps conferem`.
- [ ] Guarde as chaves (o valor vai pela entrada padrão, nunca na linha de comando):

  ```bash
  gh secret set HERMES_GOVERNANCA_CHAVE --repo NOVA_ORG/.github --env hermes-governanca < ~/.hermes-apps/NOVA_ORG/governanca.pem
  gh secret set HERMES_LEITURA_CHAVE --org NOVA_ORG --visibility all < ~/.hermes-apps/NOVA_ORG/leitura.pem
  # depois do setup org criar o environment hermes-entrega em cada produto:
  gh secret set HERMES_ENTREGA_CHAVE --repo NOVA_ORG/<produto> --env hermes-entrega < ~/.hermes-apps/NOVA_ORG/entrega.pem
  ```

  (Confira os nomes reais dos arquivos em `~/.hermes-apps/NOVA_ORG/`.)
- [ ] Client IDs (não são segredo): rode o script com
  `--governanca-client-id ... --leitura-client-id ... --entrega-client-id ...`.
- [ ] **Nunca** ponha `HERMES_GOVERNANCA_CHAVE` ou `HERMES_ENTREGA_CHAVE` como secret da org ou do
  repo: qualquer branch leria. O `setup org` e o script acusam a cópia.
- [ ] Repositório criado pelo portal: a Governança cria o repo e ele entra na instalação dela.
  Confirme no smoke test (seção 11); se não entrar, adicione-o à instalação e rode o `setup org`.

### PAT de reserva e `permitir_pat`

- Na org nova, **não crie o `HERMES_PAT`**. Comece com as Apps.
- Publique `governanca.permitir_pat: false` no `hermes-org.yml` assim que o `hermes apps conferir`
  passar: o engine passa a recusar qualquer token que não seja de instalação de App (`ghs_`).
- Se precisar do PAT numa emergência: token fine-grained de uma conta de serviço, com validade
  curta, só nos repos necessários, secret da org `HERMES_PAT`, `permitir_pat: true` por PR; depois
  volte e revogue.

---

## 4. Times e `hermes-org.yml`

### Times

| Time | Para quê | Onde aparece |
|---|---|---|
| `plataforma-hermes` | donos da plataforma | CODEOWNERS de engine, docs, portal; sugestão para `administradores` |
| `hermes-emergencia` | **quebra-vidro**: único bypass do ruleset `hermes-main`; cada uso abre issue de pós-morte | `governanca.quebra_vidro.time` |
| `banco-de-dados` | dono das migrações (DB003) | CODEOWNERS dos repos com banco |
| `<squad>` | o time do produto | CODEOWNERS, `hermes.yml` |
| `<squad>-lead` | aprova promoção para produção | `aprovadores` no `hermes.yml` (`NOVA_ORG*<squad>-lead`) |
| `<squad>-release-manager` | aceite de release/hotfix | `hermes.yml` |
| (opcional) `<squad>-qa` | aceite da candidata | `hermes.yml` |

- [ ] Crie com o script (`--squad <nome>` por squad; `--copiar-times` recria a estrutura do sandbox,
  sem membros).
- [ ] Adicione os membros (**manual**). Quebra-vidro: poucas pessoas, de plantão; tire quem criou
  o time se não for do plantão (o GitHub o põe como maintainer).
- [ ] Aprovador por time (`NOVA_ORG*time`) só funciona com a App Leitura.

### `hermes-org.yml` (repo `.github` da org nova)

| Campo | Valor na org nova |
|---|---|
| `engine.repo` | `NOVA_ORG/hermes-engine` |
| `engine.ref` | `hermes/v0.46.3` (igual aos callers) |
| `registry` | `ghcr.io/nova_org` (minúsculo) ou o registry interno (D2) |
| `runner` | `ubuntu-latest` ou o label do runner próprio |
| `aprovadores_padrao` | times, não pessoas: `[NOVA_ORG*plataforma-hermes]` |
| `administradores` | `[NOVA_ORG*plataforma-hermes]` (veem Políticas no portal e dão `/aprovar` no pedido de repo) |
| `governanca.repositorios` | `hermes-engine`, `hermes-portal`, `hermes-docs`, `hermes-politicas` e os produtos que migraram |
| `governanca.aprovacoes_minimas` | **1** ou mais (no sandbox era 0, porque havia uma pessoa só) |
| `governanca.code_owners` | `true` |
| `governanca.fila_de_merge` | `true` |
| `governanca.modo_dev_no_repo` | `false` em produção (ou mantenha `true` com prazo curto) |
| `governanca.permitir_pat` | `false` depois das Apps prontas |
| `governanca.quebra_vidro.time` | `hermes-emergencia` |
| `identidade.nome` | nome da plataforma na empresa |
| `identidade.documentacao` | URL do Pages do `hermes-docs` na org nova |
| `hermes.aneis` | seção 10 |
| `implantacao.confirmar` | D3 |
| `notificacoes.teams` | canal padrão, se houver Teams |

- [ ] Workflows do `.github`: troque `ORG_ANTIGA/hermes-engine` por `NOVA_ORG/hermes-engine` nos
  três callers (`hermes-governanca`, `hermes-novo-repo`, `hermes-org-simular`); o `hermes-bump`
  não muda (lê as variables da org). Mesma tag no `uses:` e no `engine-ref`.

---

## 5. Secrets e variables

Levantados de todos os `secrets.*` e `vars.*` dos workflows de `hermes-engine`, `.github`,
`hermes-portal`, `hermes-docs` e `hermes-politicas`, e dos templates de caller do engine.

### Variables

| Nome | Nível | Para quê | Como obter / quem cria |
|---|---|---|---|
| `HERMES_ENGINE_REPO` | org | `NOVA_ORG/hermes-engine`; o `hermes-bump` instala o engine daqui | script ou `setup org` |
| `HERMES_ENGINE_REF` | org | versão do engine do robô de bump | script (`--engine-ref`) ou `setup org` (do `engine.ref`) |
| `HERMES_REGISTRY` | org | raiz das imagens: cada target publica em `<raiz>/<repositório>/<target>` (engine v0.44.0; não use mais variable por repo) | script ou `setup org` (do `registry`) |
| `HERMES_RUNNER` | org | `runs-on` de todos os jobs | script ou `setup org` (do `runner`) |
| `HERMES_GOVERNANCA_CLIENT_ID` | org | emitir token da App Governança | página da App → Client ID |
| `HERMES_LEITURA_CLIENT_ID` | org | emitir token da App Leitura | página da App → Client ID |
| `HERMES_ENTREGA_CLIENT_ID` | org | emitir token da App Entrega | página da App → Client ID |
| `HERMES_GOVERNANCA_AMBIENTE` | repo `.github` | liga o environment `hermes-governanca` no job | **só o `setup org`** (com chave e client ID no lugar) |
| `HERMES_ENTREGA_AMBIENTE` | repo de produto | liga o environment `hermes-entrega` | **só o `setup org`** |
| `HERMES_SEM_ORG` | repo | roda sem a política da org (só testes do engine) | **não crie** na org nova |

### Secrets

| Nome | Nível | Para quê | Como obter |
|---|---|---|---|
| `HERMES_GOVERNANCA_CHAVE` | environment `hermes-governanca` do `.github` | chave da App Governança (`setup org`, `hermes novo`, `hermes bump`) | `hermes apps criar` (`.pem`) |
| `HERMES_LEITURA_CHAVE` | org (todos os repos) | chave da App Leitura; obrigatória com `.github` privado | `hermes apps criar` |
| `HERMES_ENTREGA_CHAVE` | environment `hermes-entrega` de cada produto | chave da App Entrega (promoção, rollback, hotfix) | `hermes apps criar` |
| `HERMES_TEAMS_WEBHOOK` | org | avisos no Teams (repassado como `teams-webhook`) | Workflows do Teams → URL do webhook |
| `HERMES_TEAMS_CANAIS` | org | canais por repo/target (repassado como `teams-canais`) | JSON dos canais (ver docs do engine) |
| `HERMES_FORBIDDEN_LITERALS` | repo `hermes-engine` e `hermes-portal` | guard de literais proibidos no CI | lista local, fora do repo (copie do sandbox à mão) |
| `HERMES_PAT` | org | reserva; **não crie** (seção 3) | — |
| `GITHUB_TOKEN` | automático | comentários, pacotes, Releases | — |

- `hermes-docs` (Pages) e `hermes-politicas` (CI) não leem secret nem variable.
- O portal não usa secrets do Actions; a configuração dele é a seção 8.

---

## 6. Rodar o bootstrap e o `hermes setup org`

- [ ] Bootstrap em simulação e depois aplicado (precisa de `gh` como owner da `NOVA_ORG`):

  ```bash
  scripts/bootstrap-enterprise.sh --org NOVA_ORG --from ORG_ANTIGA --engine-ref hermes/v0.46.3 --squad <squad>
  scripts/bootstrap-enterprise.sh --org NOVA_ORG --from ORG_ANTIGA --engine-ref hermes/v0.46.3 --squad <squad> --apply
  ```

  Ele cria times, variables da org, libera os workflows do engine e o environment
  `hermes-governanca` (só a `main`, **sem revisores**), e lista os secrets que faltam. Rode de novo
  quantas vezes quiser. Numa org em uso ele **não sobrescreve nada**: variable da org ou
  environment `hermes-governanca` que já existe com outro valor aparece como
  `existe (diferente: manter)` e vira pendência; só troca com `--sobrescrever`. Time que já
  existe nunca muda, e secret nunca é gravado.
- [ ] `setup org` em simulação, com o `hermes-org.yml` novo:

  ```bash
  uvx --from "git+https://github.com/NOVA_ORG/hermes-engine@hermes/v0.46.3" \
    hermes setup org NOVA_ORG --config hermes-org.yml
  ```

  Leia o plano: ruleset `hermes-main` em cada repo governado, ruleset `hermes-org` no `.github`,
  ruleset das tags `hermes/v*` no engine (criar pode; mover e apagar, não), merge só por squash +
  auto-merge, secret scanning + push protection, environments `dev`/`homolog`/`prod`,
  `hermes-entrega` e `hermes-governanca`, variables da org.
- [ ] Org em uso (o `.github` ou outro repositório já existia): leia antes o que o `setup org`
  muda e sobrescreve em [Org de destino que já tem repositórios](#org-de-destino-que-já-tem-repositórios-ex-github),
  faça o merge do PR de adoção do `.github` e deixe os repositórios deles fora de
  `governanca.repositorios`.
- [ ] Aplique: o mesmo comando com `--apply`. Rode **depois** do push dos refs (repo vazio é
  pulado) e de novo depois de guardar as chaves (ele cria as variables `*_AMBIENTE`). Com o `.github`
  já protegido, ele abre PR em vez de gravar: aceite o PR.
- [ ] A partir daí, o workflow `hermes-governanca` do `.github` reaplica tudo todo dia e a cada
  mudança no `hermes-org.yml`.

### O que muda com o Enterprise

- **Rulesets em repositório privado/interno**: no Free, o `setup org` pulava esses repos
  ("repositório privado num plano sem rulesets"). Agora valem.
- **Secret scanning + push protection** com GHAS em repo privado: o `setup org` liga; confira em
  Security → Secret scanning de um repo.
- **Environments com revisores obrigatórios**:
  - `hermes-governanca` e `hermes-entrega` **não podem ter revisores nem espera**: a entrega é
    automática, a proteção é a lista de branches, e o `setup org` remove revisores que alguém puser.
  - A aprovação de produção do Hermes é o **PR de promoção** (quatro olhos, `aprovadores` do
    `hermes.yml`), não o environment. Os environments `dev`/`homolog`/`prod` recebem os Deployments
    do CD; revisor neles não segura o Hermes. Se a empresa quiser revisor em `prod` por norma, pode
    pôr (não atrapalha), mas não conte com ele como controle.
  - Onde revisor faz sentido: um environment para o `terraform apply` das `hermes-politicas`,
    quando ele existir.

---

## 7. Políticas da org (`hermes-politicas`)

- [ ] Gere o `terraform.tfvars.json` da org nova (`organizacao = "NOVA_ORG"`) e rode só `plan`.
- [ ] Mantenha a regra dos 30 dias de `plan` antes do primeiro `apply`. Atenção à GOV-ACT-002
  (SHA) e B2.
- [ ] Catálogo real e `conformidade.json` com o nome da org ficam fora do repo (pasta local do
  portal, `HERMES_PORTAL_POLICIES_DIR`).

---

## 8. Portal

O portal **não pode** reaproveitar credencial do sandbox: o client secret do OAuth e o
`HERMES_PORTAL_SESSION_SECRET` antigos foram expostos durante a revisão. **Tudo novo.**

- [ ] Crie uma **GitHub App de login** na `NOVA_ORG` (preferida ao OAuth App; o token do usuário
  vence em 8 h e vale a interseção entre a App e a pessoa):
  - Callback URL: `https://<host-do-portal>/auth/callback`
  - "Expire user authorization tokens": ligado; sem webhook.
  - Permissões de repositório: **Actions: read & write** (dispara `hermes-promover`), **Issues:
    read & write** (abre o pedido de repositório no `.github`), **Contents: read** (`hermes.yml`,
    `hermes-org.yml`), **Pull requests: read**, **Deployments: read**, Metadata: read.
    Org: **Members: read** (acesso por time). Confira com o README do portal antes de criar.
  - Instale nos repositórios do portal (os governados + `.github`).
- [ ] Gere segredos novos:

  ```bash
  openssl rand -base64 48   # HERMES_PORTAL_SESSION_SECRET (32+ caracteres)
  ```

  e um **client secret novo** na página da App. Não use `HERMES_PORTAL_SESSION_SECRET_PREVIOUS`
  (o antigo vazou: todo mundo entra de novo).
- [ ] **Revogue** o client secret e apague o OAuth App do sandbox (ou gere outro secret e descarte),
  mesmo que o sandbox continue no ar.
- [ ] Variáveis de ambiente do portal (produção):

  | Variável | Valor |
  |---|---|
  | `HERMES_PORTAL_SOURCE` | `github` |
  | `HERMES_PORTAL_ORG_REPO` | `NOVA_ORG/.github` |
  | `HERMES_PORTAL_REPOS` | extras fora de `governanca.repositorios` (opcional) |
  | `HERMES_PORTAL_ACCESS` | `NOVA_ORG` ou `NOVA_ORG*<time>` |
  | `HERMES_PORTAL_OAUTH_CLIENT_ID` | client ID da App de login (novo) |
  | `HERMES_PORTAL_OAUTH_CLIENT_SECRET` | client secret **novo** |
  | `HERMES_PORTAL_SESSION_SECRET` | gerado agora |
  | `HERMES_PORTAL_REQUIRE_GITHUB_APP` | `true` |
  | `HERMES_PORTAL_TRUSTED_PROXIES` | número de proxies na frente (ex.: `1`) |
  | `HERMES_PORTAL_TOKEN` | token de leitura de serviço (Members: read para `HERMES_PORTAL_ACCESS`), se usado |
  | `HERMES_PORTAL_TEAMS_FILE` | só se a API de times não servir |
  | `HERMES_PORTAL_DOCS_URL` | URL dos docs na org nova |
  | `HERMES_PORTAL_POLICIES_ENABLED` / `HERMES_PORTAL_POLICIES_DIR` | área de Políticas (só admins), pasta local |
  | `HERMES_BRAND_DIR` | pacote de marca (fora do repo) |

  **Nunca** em produção: `HERMES_PORTAL_DEV_NO_AUTH`, `HERMES_PORTAL_DEV_ADMIN`,
  `HERMES_PORTAL_DISPATCH_TOKEN`, `HERMES_PORTAL_DISPATCH_USES_READ_TOKEN`,
  `HERMES_PORTAL_ALLOW_HTTP_LOCALHOST`, `HERMES_PORTAL_FIXTURES_DIR`.
- [ ] Segredos do portal num cofre (Key Vault, Secrets Manager ou Secret do cluster), não em
  arquivo no repositório.
- [ ] TLS no proxy; encaminhar `Host` e `X-Forwarded-Proto`; apagar `X-Forwarded-For` vindo de fora.

---

## 9. Argo CD e cluster

- [ ] **Repositórios**: cada Application/ApplicationSet troca `repoURL` de
  `https://github.com/ORG_ANTIGA/<repo>.git` para `https://github.com/NOVA_ORG/<repo>.git`.
  Com repos internos, o Argo precisa de credencial: GitHub App só leitura (Contents: read) ou deploy
  key por repo, num `repo-creds` com prefixo `https://github.com/NOVA_ORG/`.
- [ ] **Imagens**: o PR de referências do produto (passo 2) já aponta os overlays
  (`infra/kubernetes/kustomize/<target>/overlays/<ambiente>/`) para o registry novo: o `name`
  fica (é a chave que a base e o `banco.yaml` usam) e `newName: <registry>/<repositório>/<target>`
  leva o mesmo digest, como a promoção do engine v0.44+ faz. Com `--copiar-imagens`, esses
  digests já estão no registry novo e o Argo CD do cluster novo sincroniza sem build. Tirar o
  `newName` (trocar `image:` da base, `imagem:` do `banco.yaml` e `name` dos overlays pelo nome
  novo) é opcional e fica para depois, num PR próprio. No GHCR cada imagem é um pacote próprio:
  o token do cluster precisa ler cada `<repositório>/<target>` (e `-banco`).
- [ ] **imagePullSecret** em cada namespace de ambiente, com leitura no registry novo (GHCR:
  token de conta de serviço com `read:packages`; GitHub App não serve para o GHCR).
- [ ] **D3: o CD avisa o Hermes (GitHub Deployments)** e liga a confirmação:
  1. Crie a **GitHub App do CD** (separada das Apps do Hermes) com **Deployments: Read and write**,
     instale nos repositórios de produto e configure o Argo CD Notifications (serviço `github`,
     gatilhos de sucesso e falha, `environment` = `<ambiente>/<target>`, `requiredContexts: []`,
     `autoMerge: false`). Reserva, sem App: o relay com token (`hermes-cd-relay`, engine
     v0.46.3), com o token de uma conta de serviço guardado só num Secret do cluster.
  2. Confira na aba **Deployments** de um repositório que uma promoção para dev aparece como
     `dev/<target>` com o commit do merge.
  3. Só então ligue `implantacao.confirmar: true` (no `hermes-org.yml` ou no `hermes.yml` de cada
     repositório, num PR). Antes disso, toda promoção para com `DPL001`.
  4. Repositórios que já existem **com banco (Liquibase)**: ponha `progressDeadlineSeconds: 300`
     no `base/deployment.yaml` de cada target (o `hermes init`/`hermes novo` da v0.46.3 já geram
     assim) ou `implantacao.prazo_minutos: 20`. Sem isso, a falha do rollout chega depois do prazo
     e o `DPL001` sai como "não confirmada no prazo" em vez de "falhou".
- [ ] Ensaio local: `examples/cluster-local/up.sh` aceita `HERMES_ORG=NOVA_ORG` e
  `GHCR_TOKEN`/`REGISTRY`.

---

## 10. Anéis e o primeiro bump

Proposta para o bloco `hermes` do `hermes-org.yml` da org nova:

```yaml
hermes:
  aneis:
    0: [".github", sandbox-single, tutorial-validacao]   # canários da plataforma
    1: [<primeiro produto piloto>]
  anel_padrao: 2        # todos os outros produtos
  espera_dias_uteis: {1: 3, 2: 5}
  automerge: false
  segurar: false
```

- `.github` sempre no anel 0 (o `setup org` e a simulação precisam conhecer os campos novos).
- `hermes-engine`, `hermes-portal`, `hermes-docs`, `hermes-politicas` não recebem bump (não
  chamam o engine por caller de produto).
- [ ] Todos os repos começam na mesma versão (`hermes/v0.46.3`): o PR de referências do
  `migrar-repos.sh` fixa a `--engine-ref` em cada um, mesmo nos que estavam numa versão antiga.
- [ ] Primeiro bump: na próxima versão do engine, `gh workflow run hermes-bump.yml -R NOVA_ORG/.github -f dry-run=true`,
  leia o plano e rode sem `dry-run`. Espera-se PR só no anel 0 no dia da Release.
- [ ] Para segurar: issue no `.github` com a etiqueta `hermes-segurar-anel` (crie a etiqueta).

---

## 11. Smoke test depois da migração

Rode na ordem; cada item depende do anterior.

- [ ] `scripts/bootstrap-enterprise.sh --org NOVA_ORG --from ORG_ANTIGA` → resumo sem erro; só
  pendências opcionais (Teams).
- [ ] `hermes apps conferir NOVA_ORG --config hermes-org.yml` → tudo confere.
- [ ] `hermes setup org NOVA_ORG --config hermes-org.yml` (simulação) → tudo `ok`, nada `pendente`.
- [ ] Workflow `hermes-governanca` do `.github` (Run workflow) verde, usando a App (sem `⚠` de PAT
  no resumo).
- [ ] PR no `.github` mexendo no `hermes-org.yml` → check `simular` verde, comentário com o resultado.
- [ ] `git ls-remote --tags` igual entre sandbox e org nova no engine; Release `hermes/v0.46.3` é a
  "latest".
- [ ] Tag protegida: `git push --delete origin hermes/v0.46.3` no engine é **recusado**.
- [ ] Push direto na `main` de um produto é **recusado** (ruleset `hermes-main`).
- [ ] Commit com um segredo de teste (ex.: token falso no formato do GitHub) é barrado pelo
  **push protection**.
- [ ] `hermes-liquibase:0.43.2` existe em `ghcr.io/nova_org` e um repo com banco consegue puxá-la.
- [ ] Num produto canário (`sandbox-single`): PR pequeno → `Hermes CI` verde → merge pela fila →
  build publica `ghcr.io/nova_org/<repositório>/<target>` assinada → PR de promoção aberto pela **App Entrega**
  (autor = App, sem `⚠`) → aprovação por outra pessoa → merge → Argo sincroniza `dev` → Deployment
  aparece no repo.
- [ ] Promoção até `prod` com o aceite (quatro olhos) e o Teams avisando, se configurado.
- [ ] `hermes quebra-vidro`: um membro de `hermes-emergencia` faz push direto; abre a issue de
  pós-morte.
- [ ] **Portal**: login com a App nova; quem está fora de `HERMES_PORTAL_ACCESS` vê `/sem-acesso`;
  repositórios aparecem; "Promover" dispara o workflow.
- [ ] **Pedido de repositório pelo portal**: wizard "Criar single repo" → issue `hermes: criar
  <nome>` no `.github` com o plano publicado pelo `hermes-novo-repo` → outra pessoa, admin, comenta
  `/aprovar` → repo criado pela App Governança (privado/interno, push protection, squash) →
  issue com a etiqueta `pronto` e fechada → PR de governança no `.github` (nome em
  `governanca.repositorios`) → merge → `setup org` aplica o ruleset → primeiro PR no repo novo com
  `Hermes CI` verde. Confira também que o repo novo entrou na instalação da App Governança.
- [ ] Quem pediu **não** consegue aprovar o próprio pedido (resposta explicando os quatro olhos).

---

## 12. Rollback

O sandbox continua intacto até o fim (por isso o push em vez da transferência).

- **Antes de os produtos trocarem o Argo**: abandone a org nova; nada mudou para ninguém.
- **Depois**: volte o `repoURL` e o registry do Argo para o sandbox (os overlays antigos continuam
  na `main` do sandbox); o portal volta para a configuração antiga **com segredos novos** (o antigo
  vazou de qualquer jeito).
- Mudanças feitas na org nova que precisam voltar ao sandbox: `git push` dos commits para o
  repo do sandbox, por PR.
- Não apague nada no sandbox, não revogue as Apps novas e não arquive os repos antigos antes de
  duas semanas de operação normal na org nova.
- Depois do prazo: arquive os repos do sandbox, apague o `HERMES_PAT` de lá e revogue o PAT.

---

## 13. Decisões em aberto

| # | Decisão | Onde |
|---|---|---|
| B1 | Resolvido no engine v0.43.4 (engine interno com a App Leitura) | seção 0 |
| B2 | Pinagem por SHA na org contra caller por tag | seção 0 |
| D2 | Registry (GHCR ou interno + espelho) | seções 0, 9 |
| D3 | Retorno do Argo antes de promover: App do CD (preferida) ou relay com token, e `confirmar: true`; ou `confirmar: false` | seções 0, 9 |
| D4 | Resolvido no engine v0.46.1 (`auto_init`, sem force) | seção 0 |
| D5 | Nomes reais dos times e prefixo das Apps | seções 3, 4 |
| P2 | Itens P2 do portal (contraste, sublinhado de links, rótulos de região, "segurança silver", aviso das rotas antigas, busca) seguem abertos; não bloqueiam a migração | `REVISAO-PREMIUM.md` |
| — | Conta de serviço dona das Apps e do token do GHCR do cluster | seções 3, 9 |
| — | Ensaio ao vivo de `release/X.Y` e `terraform apply` (30 dias de plan) | `PENDENCIAS-ORG.md` |
