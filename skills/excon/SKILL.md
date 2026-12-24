---
name: excon
description: Write, review, debug and test Ruby code that makes HTTP requests with the excon gem. Use when code calls Excon or a project's API client is built on it, for options, errors, retries, redirects, timeouts, proxies, TLS or stubbing requests in tests.
---

# Using excon

Excon does little by default. Its options differ from those of Faraday, HTTParty and other clients, so don't guess names from them. The README in the gem has the full reference: `$(bundle show excon)/README.md`.

## Invalid options are ignored silently

An unknown option such as `json:` or `follow_redirects:` has no effect, and excon only warns with `ruby -w` or `EXCON_DEBUG=1`. `EXCON_DEBUG` also prints requests and responses, so avoid it where bodies are sensitive. To raise instead, for instance in a test helper:

```ruby
Excon.set_raise_on_warnings!(true)
```

Valid options are in `Excon::VALID_CONNECTION_KEYS`, plus the `valid_parameter_keys` of each middleware.

## Requests

```ruby
connection = Excon.new('https://api.example.com',
  headers: { 'Authorization' => "Bearer #{token}" },
  persistent: true) # keep the socket open between requests

response = connection.post(
  path: '/v1/users',
  headers: { 'Content-Type' => 'application/json' }, # merged with the connection's
  body: JSON.generate(name: 'Ada'),
  expects: [200, 201]
)
user = JSON.parse(response.body)
```

- `:body` is a String or IO, never a Hash. Encode JSON or forms (`URI.encode_www_form`) yourself and set `Content-Type`. Parse response bodies yourself too.
- `:path` replaces the path in the connection's URL. With `Excon.new('https://api.example.com/v1')`, `path: '/users'` requests `/users`, not `/v1/users`.
- `:query` takes a Hash and does the escaping.

## Errors

4xx and 5xx responses don't raise unless you pass `:expects`. With it, any other status raises a subclass of `Excon::Error::HTTPStatus`:

```ruby
begin
  connection.get(path: '/v1/users/1', expects: 200)
rescue Excon::Error::NotFound
  nil
rescue Excon::Error::HTTPStatus => e
  logger.error("HTTP #{e.response.status}")
  raise
end
```

Connection failures raise `Excon::Error::Socket` (`Excon::Error::Certificate` for TLS verification) and timeouts raise `Excon::Error::Timeout`. All inherit from `Excon::Error`.

## Retries

Retry options do nothing without `idempotent: true`. Set it only on requests that are safe to repeat. Bad statuses are retried only if `:expects` makes them raise, and then only 408, 429 and 5xx by default.

```ruby
connection.get(path: '/v1/users', expects: 200,
  idempotent: true, retry_limit: 3, retry_interval: 1)
```

`:retry_limit` counts every attempt, so 3 is one request and up to two retries.

## Redirects

Redirects aren't followed by default. Put the middleware first, because after `Expects` the 3xx raises before it can be followed:

```ruby
Excon.get(url, expects: 200,
  middlewares: [Excon::Middleware::RedirectFollower] + Excon.defaults[:middlewares])
```

## Timeouts

`:connect_timeout`, `:read_timeout` and `:write_timeout` default to 60 seconds each. To limit the whole request, set `:timeout`, which has no default.

## Proxies

`HTTP_PROXY` and `HTTPS_PROXY` override the `:proxy` option, except for hosts in `NO_PROXY`. Pass `disable_proxy: true` to use no proxy.

## TLS

Don't fix a certificate error with `ssl_verify_peer: false`, least of all in `Excon.defaults`. Trust the right CA with `:ssl_ca_file`, which replaces the default CAs. To trust a private CA as well as the defaults, pass an `:ssl_cert_store` (see "Trusting your own CA" in the README).

## Testing

```ruby
Excon.defaults[:mock] = true # or mock: true on a connection or request

Excon.stub({ method: :get, host: 'api.example.com', path: '/v1/users' },
           { status: 200, body: '[]' })
```

- The newest matching stub wins, so add general stubs before specific ones.
- Omitted keys match anything. Values can be regular expressions.
- A request that matches no stub raises `Excon::Error::StubNotFound`.
- After each test, call `Excon.verify_stubs` to raise if a stub was never used, then `Excon.stubs.clear`, in an `ensure`, as stubs are global.
