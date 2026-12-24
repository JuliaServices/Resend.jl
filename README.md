# Resend.jl

[![CI](https://github.com/JuliaServices/Resend.jl/actions/workflows/ci.yml/badge.svg)](https://github.com/JuliaServices/Resend.jl/actions/workflows/ci.yml)

Send email from Julia through [Resend](https://resend.com)'s API and verify
Resend webhooks. Requests and answers are typed structs, and the package
compiles with `juliac --trim=safe`.

It covers sending one email (`POST /emails`), batch sending up to 100 emails
(`POST /emails/batch`), and verifying and parsing Svix / Standard Webhooks
deliveries.

## Use

Set the API key for a block of code; every send inside uses it.

```julia
using Resend

Resend.with_resend(ENV["RESEND_API_KEY"]) do
    response = Resend.send_email(Resend.SendEmailRequest(;
            from = "Team <team@example.com>",
            to = "player@example.com",
            subject = "Welcome",
            text = "Glad you're here.",
            html = "<p>Glad you're here.</p>");
        idempotency_key = "welcome-player-42")   # safe to send again
    response.id                                  # Resend's id for the email
end
```

`SendEmailRequest` takes Resend's fields: `from`, `to`, `subject`, `text`,
`html`, `cc`, `bcc`, `reply_to`, `scheduled_at`, and `headers`. Fields left
`nothing` are not sent. Control characters in header fields and envelope-overriding
custom headers are rejected with `ArgumentError`, and line breaks or tabs in
`subject` are flattened to spaces.

To send up to `Resend.MAX_BATCH_SIZE` (100) emails in one strict-validation
request, pass a vector of `SendEmailRequest`s to `Resend.send_email_batch`:

```julia
responses = Resend.send_email_batch(requests; idempotency_key = "batch-42")
```

Pass `base_url` to `with_resend` to point the client at another server, such as
a local stub in tests.

## Webhooks

Verify Resend's `svix-id`, `svix-timestamp`, and `svix-signature` headers with
your `whsec_` signing secret before parsing the JSON payload:

```julia
if Resend.verify_webhook(req, ENV["RESEND_WEBHOOK_SECRET"])
    event = Resend.parse_webhook(req.body)
end
```

You can also pass raw `body`, `svix_id`, `svix_timestamp`, `svix_signature`, and
`secret` directly to `Resend.verify_webhook`.

## Errors and retries

- `Resend.APIError`: Resend refused the request. It carries the HTTP `status`,
  Resend's error `name` (such as `"validation_error"`), and its `message`.
  `Resend.is_retryable(err)` reports whether a refusal is transient (HTTP 408,
  425, 429, 5xx, or 409 `concurrent_idempotent_requests` / `resource_locked`).
- HTTP.jl's connection and timeout errors cover failures talking to Resend.
  Each send has 10 seconds to connect, 30 seconds between reads, and a
  40-second HTTP deadline across all attempts and waits.

A send whose answer was lost may still have gone out, so retry with the same
`idempotency_key`: for 24 hours Resend answers a repeated key with the first
send's answer instead of sending again.

By default, `retries = 0` leaves retries to you. Set `retries` to allow up to
that many extra attempts for each email or batch with a nonblank
`idempotency_key`. Use a unique key for each new send.

```julia
Resend.with_resend(ENV["RESEND_API_KEY"]; retries = 4) do
    Resend.send_email(request; idempotency_key = "welcome-player-42")
end
```

Automatic retries cover transient connection failures before the response
headers and HTTP 408, 429, 500, 502, 503, and 504. For a 429, the client needs
a short `Retry-After` because a 429 can also mean your quota is exhausted.
On 429 and 503 it waits for the requested 0 to 5 whole seconds. If it cannot
honor a `Retry-After` header, it returns the error immediately.

Independently of this setting, HTTP.jl can resend a request on a new HTTP/2
connection when the server signals that it did not process the original.
