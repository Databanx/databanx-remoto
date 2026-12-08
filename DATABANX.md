# Databanx Remoto

Cliente de suporte remoto da Databanx para os nossos clientes, derivado do [RustDesk](https://github.com/rustdesk/rustdesk)
(AGPL-3.0). O cliente final só recebe conexões: abre o programa, passa ao suporte o **ID** e a **senha** que aparecem na
tela e aceita (ou recusa) a conexão quando o técnico chega.

## O que muda em relação ao RustDesk

Tudo fica em `src/databanx.rs`, aplicado em `load_custom_client()` no lugar do `custom.txt` assinado do RustDesk:

- **Só entrada** (`conn-type=incoming`): tela única com ID e senha, sem campo de conexão, catálogo, recentes, favoritos,
  conta nem configurações (`disable-settings`, `disable-ab`, `disable-account`). O cliente recusa conexões de saída.
- **Servidor da Databanx embutido**: `remoto.databanx.com.br`, com a chave pública do hbbs, por WebSocket (HTTPS, porta 443).
- **Senha mais clique**: o técnico precisa da senha certa e, depois dela, o cliente ainda clica em "Aceitar" na janela
  de conexão (`require-click-after-password`, `handle_databanx_login` em `src/server/connection.rs`). Senha vazia ou
  errada não abre a janela, e o "Aceitar" é ignorado enquanto a senha não foi conferida. Só vale a senha temporária.
- **Sem atualização automática**: ela trocaria este build pelo RustDesk original.
- **Marca**: nome `DatabanxRemoto` (sem espaço porque os comandos de serviço do Windows usam o nome sem aspas), ícones em
  `res/` e `flutter/windows/runner/resources/`, logos em `flutter/assets/logo_light.png` e `logo_dark.png`, metadados em
  `flutter/windows/runner/Runner.rc`. Os PNGs de `flutter/assets` são ignorados pelo `.gitignore` do upstream: use
  `git add -f` ao trocá-los.

## Build e download

Os workflows do upstream que disparam sozinhos (CI, nightly, tag, F-Droid) foram removidos do fork; ficaram só os
reutilizáveis que o build Windows usa. O workflow `Databanx Remoto (Windows)` (`.github/workflows/databanx-windows.yml`, derivado do `flutter-build.yml`) gera
para Windows x64:

- `DatabanxRemoto-<versão>-x86_64.exe`: executável portátil, roda sem instalar (uso típico do atendimento);
- `DatabanxRemoto-<versão>-x86_64.msi`: instalador, deixa o serviço rodando com o Windows.

Ele roda manualmente (`gh workflow run databanx-windows.yml --ref databanx`, artefatos no run) e a cada tag `v*`, que
publica uma Release com os dois arquivos, cópias com nome fixo (`DatabanxRemoto-x86_64.exe` e `.msi`, usadas no link
`releases/latest/download/...`) e `SHA256SUMS.txt`. A página de download fica em `suporte.databanx.com.br` (repositório `databanx-suporte`).

Os binários não são assinados (sem certificado de assinatura de código): o Windows SmartScreen pode avisar na primeira
execução.

## Servidor (hbbs/hbbr)

O servidor de ID e relay da Databanx (`remoto.databanx.com.br`) roda com a imagem `rustdesk/rustdesk-server` e atende
os clientes por WebSocket em HTTPS (`/ws/id` e `/ws/relay`). O cliente aponta `api-server` para
`https://remoto.databanx.com.br` só para o transporte usar `wss://`; não há API do Server Pro por trás. A operação do
servidor (onde roda, backup da chave) fica na documentação interna da Databanx: trocar a chave do servidor obriga a
gerar um cliente novo.

## Técnico do suporte

O técnico usa o RustDesk normal (1.4 ou mais novo) com, em Configurações → Rede:

- Servidor de ID: `remoto.databanx.com.br`
- Servidor de relay: `remoto.databanx.com.br`
- Servidor de API: `https://remoto.databanx.com.br` (sem ele o WebSocket sai em `ws://`, porta 80)
- Chave: `XFHtCgwibchXkDMEXYhZKga9qIDfqOGgOfmGexGoLRc=`
- "Usar WebSocket" ligado

Depois é só digitar o ID e a senha que o cliente informar e esperar ele clicar em "Aceitar". Sem a senha certa a janela
de aceite nem aparece para o cliente.

## Atualizar a partir do upstream

O branch padrão é `databanx`. Para trazer uma versão nova do RustDesk: `git fetch upstream`, merge da tag no `databanx`,
resolver conflitos nos arquivos acima e conferir que `databanx-windows.yml` continua batendo com os passos de Windows do
`flutter-build.yml`.

## Licença

AGPL-3.0, como o RustDesk (`LICENCE`). O código-fonte desta versão modificada fica público neste repositório, e a tela
do cliente mantém o link "Powered by RustDesk".
