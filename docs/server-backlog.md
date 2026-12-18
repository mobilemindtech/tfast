# Backlog: servidor e framework (segurança, desempenho, HTTP/1.0–1.1)

O servidor nasceu como `examples/httpd.tcl` no projeto
[tjit](https://github.com/mobilemindtech/tjit) e foi movido para cá. Este
documento acompanha as lacunas levantadas na revisão dele.
Status: `[x]` feito (com teste em `tests/server.test`, salvo onde indicado),
`[ ]` pendente,
`[-]` fora do escopo (motivo ao lado).
Os testes ficam em `tests/server.test` (`tclsh9.0 tests/all.tcl server`).

## Segurança: parsing (request smuggling)

- [x] S1. Espaço entre o nome do header e `:` → 400 (RFC 9112 §5.1)
- [x] S2. Nome do header só com `tchar`; obs-fold (linha que começa com SP/HT) → 400
- [x] S3. CR/LF soltos, NUL e outros controles no head → 400
- [x] S4. Linha do chunk estrita: hex, extensões só com caracteres visíveis, CRLF;
      trailers validados como campos
- [x] S5. Versão exata `HTTP/1.0`/`HTTP/1.1` (505 para outras `HTTP/x.y`);
      método como token; target sem controles nem espaços (origin, absolute,
      `*` só com OPTIONS)
- [x] S6. `Host` obrigatório e único em HTTP/1.1 → 400
- [x] S7. `Transfer-Encoding` em pedido HTTP/1.0 → 400 e fecha

## Segurança: resposta

- [x] S8. Headers da aplicação validados (nome token, valor sem CR/LF/controles);
      `content-length`, `transfer-encoding`, `connection`, `date` são do servidor
- [x] S9. Qualquer erro ao montar a resposta → 500, sem corromper a conexão
- [x] S10. Lingering close: half-close e drenagem antes de fechar (sem RST que
      apague a resposta de erro)

## Segurança: recursos (DoS)

- [x] S11. Limite de conexões global e por IP (entre threads, via `tsv`) → 503 +
      `Retry-After`
- [x] S12. Slow read / slow body: taxa mínima (`MINRATE`) em vez de renovar o
      prazo a cada byte (verificado à mão: sem teste automático)
- [x] S13. Pipeline: compactação do buffer uma vez por evento; no máximo
      `MAXPIPE` respostas por evento (justiça entre conexões)
- [-] S14. TLS: `tjit::net` lê/escreve o fd direto, o que ignora um canal
      `tls`. Use um proxy reverso (nginx, haproxy, caddy) na frente
- [-] S15. EMFILE no accept: o Tcl não deixa tratar. Mitigação: `-maxconn`
      abaixo de `ulimit -n`

## Conformidade HTTP/1.1

- [x] C1. HEAD sem body (com o Content-Length que o GET teria)
- [x] C2. 1xx/204/304 sem body; 204/304 sem Content-Length
- [x] C3. Header `Date` (cache de 1 s)
- [x] C4. `Connection` lido como lista de tokens
- [x] C5. `Expect` diferente de `100-continue` → 417; ignorado em HTTP/1.0
- [x] C6. Tabela completa de reason phrases
- [x] C7. CRLF antes da request-line ignorados
- [x] C8. CONNECT, TRACE e métodos desconhecidos → 501; 405 + `Allow`;
      `OPTIONS` (inclusive `*`)

## Features

- [x] F1. Bodies grandes: gravados num arquivo temporário (Content-Length e
      chunked) até `-maxbody`
- [x] F2. Respostas em streaming (chunked em 1.1; fechamento em 1.0)
- [x] F3. Arquivos estáticos (`tfast register public dir DIR`, em `/public`): MIME, `index.html`, sem
      path traversal, symlinks e dotfiles
- [x] F4. Requests condicionais: ETag/Last-Modified, `If-None-Match`,
      `If-Modified-Since` → 304
- [x] F5. Range: 206/416, `If-Range`, `Accept-Ranges`
- [x] F6. gzip conforme `Accept-Encoding` (com q-values), `Vary`
- [x] F7. Helpers do `Request` (`path`, `query`, `params`, `param`, `form`,
      `cookies`, `multipart`, `body`, `raw-body`, `bodyfile`, `remote`) e do
      `Response` (`cookie`)
- [x] F8. Roteamento pelo router do tfast: `tfast get /a/:id/*`, 404/405, HEAD
      e OPTIONS automáticos
- [x] F9. WebSocket (RFC 6455): handshake, text/binary, fragmentação,
      ping/pong, close, limites, keepalive (precisa do `sha1` do tcllib)
- [x] F10. Access log (formato combined), `-log FILE|-`
- [x] F11. Graceful shutdown: `quit` no stdin (`-console 1`) ou
      `tfast stop`; prazo `-grace`
- [x] F12. Limite de requests por conexão (`MAXREQS`; sem teste automático)
- [x] F13. Headers de segurança padrão (`x-content-type-options: nosniff`)
- [-] F14. HTTP/2 (h2c): fora do escopo

## Framework: desempenho e segurança (revisão de 2026-12)

- [x] Router em trie de segmentos (`router/router.tcl`): sem objeto por
      rota nem `clone` por pedido; o custo não cresce com o número de rotas
      (2, 50 e 500 rotas: ~22 µs por pedido, antes 445 µs, 1 050 µs e ~7 ms)
- [x] Request e Response como records do tjit; dispatch, router e `req`
      como `tjit::proc`. Ensembles `req` e `resp` para conveniência; os
      objetos `Props` e o rastreio/destruição por pedido foram removidos.
      bombardier, 1 worker, 32 conexões: 1 900 → 6 800 req/s (2 rotas),
      950 → 6 300 (50 rotas); o servidor sozinho dá ~10 000
- [x] HEAD respondia 405 quando um `ns -enter` de qualquer método valia
      para o caminho; agora só um middleware só de HEAD impede o GET
- [x] Regex de parâmetro: os parênteses internos eram apagados
      (`:x((?:ab)+)` quebrava); parâmetro mal formado é erro no registro
- [x] `-maxform` (8 MB) para form, multipart e JSON, e no máximo 1000
      campos (query, form, partes): antes um corpo de 64 MB era lido e
      parseado inteiro a cada `$req param`, e o hash de strings do Tcl
      não tem semente (hash flooding). Erros do cliente com
      `status_error` viram o status (413, 400, 415) e não 500
- [x] Middlewares prontos (`http/middleware.tcl`): cors (várias origens,
      credentials, Vary), json_body, form_body, basic_auth, bearer_auth,
      security_headers, request_id, body_limit, rate_limit (tsv, entre
      workers), origin_check (CSRF/CSWSH), etag; `tfast use`
- [x] Removidos restos do trails: controllers, scaffold, `register
      routes`, roles, campos tpl-* da resposta
- [ ] Nós da trie como record: hoje o `Walk` faz ~1 µs de chamadas a
      `dict get` (os nós são dicts)
- [ ] rate_limit com janela deslizante (hoje janela fixa: até 2× o limite
      na virada)

## Próximos passos possíveis

- [x] Primeiro pedido de cada thread leva ~0,5 s: é o custo da primeira
      chamada dos procs compilados no tjit, mesmo depois de
      `tjit::compile` (geração preguiçosa do MIR). Com
      `JT_CONFIG="-background 1"` o módulo compila numa thread à parte e o
      primeiro pedido leva ~5 ms (`docs/design.md` §59 do tjit). Sem a opção, o
      comportamento não muda
- [ ] Teste automático de slow read e de 408 (hoje verificados à mão: os
      prazos de 10–15 s deixam a suíte lenta); expor os prazos como opções
- [ ] `-maxperip` padrão 1024: um benchmark local com mais conexões
      recebe 503 (use `-maxperip 0`)
- [ ] `sendfile -dontwait` em libjtmir: arquivos estáticos sem copiar para o
      processo (hoje são lidos em pedaços de 64 KB e enviados com
      `send -dontwait`)
- [ ] Sinais (SIGTERM/SIGHUP) para shutdown/reload: o Tcl 9 puro não tem;
      precisaria de uma extensão ou FFI (`signalfd`)
