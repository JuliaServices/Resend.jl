"""
    Resend

Sends email through Resend's API (`POST /emails` and `POST /emails/batch`) and
verifies and parses Resend's Standard Webhooks (Svix) deliveries. Requests and
answers are typed structs, a refused request throws [`APIError`](@ref) with
Resend's status and message, and an idempotency key makes a repeated send safe.

Requests use the client that [`with_resend`](@ref) sets for a block of code.
Set `retries` there to retry keyed sends when Resend is busy or briefly down.

The package compiles with `juliac --trim=safe`.
"""
module Resend

using HTTP, JSON, SHA, ScopedValues

"Resend's API host."
const API_BASE_URL = "https://api.resend.com"

# Resend keeps an idempotency key for 24 hours and accepts up to 256 characters.
const MAX_IDEMPOTENCY_KEY_LENGTH = 256

# Resend accepts at most 100 emails in a single batch call.
const MAX_BATCH_SIZE = 100

# Default clock skew tolerance (seconds) when verifying Svix / Standard Webhooks signatures.
const WEBHOOK_MAX_SKEW_SECONDS = 300

# A send usually runs inside someone's web request or a delivery sweep, so it
# gives up after 10 s without a connection or 30 s without a byte of the answer.
const CONNECT_TIMEOUT_SECONDS = 10
const READ_IDLE_TIMEOUT_SECONDS = 30

# One HTTP deadline covers all attempts and the waits between them.
const REQUEST_TIMEOUT_SECONDS = 40

# Keep automatic retries short. The caller can schedule a longer wait.
const MAX_RETRY_AFTER_SECONDS = 5

const _EMAIL_HEADER_DISALLOWED_CHARS = r"[\x00-\x1f\x7f\u0080-\u009f]|\v"
const _EMAIL_SUBJECT_CONTROL_CHARS = r"[\x00-\x08\x0e-\x1f\x7f\u0080-\u009f\u200e\u200f\u202a-\u202e\u2066-\u2069]+"
const _EMAIL_HEADER_NAME_PATTERN = r"\A[A-Za-z0-9-]{1,64}\z"
const _FORBIDDEN_CUSTOM_EMAIL_HEADERS = (
    "from", "to", "cc", "bcc", "subject", "reply-to", "return-path", "sender",
    "dkim-signature", "mime-version", "content-type", "content-transfer-encoding",
)

"""
    SendEmailRequest(; from, to, subject, text = nothing, html = nothing, ...)

One email for [`send_email`](@ref) or [`send_email_batch`](@ref). Fields are
Resend's own: `from` may carry a display name (`"Team <team@example.com>"`), and
`to`, `cc`, `bcc`, and `reply_to` take one address or a vector of them (`to` at
most 50). Give `text`, `html`, or both. `scheduled_at` delays delivery: an ISO
8601 time or a phrase such as `"in 1 hour"`. `headers` adds headers to the email
itself. Fields left `nothing` are not sent.
"""
@kwarg struct SendEmailRequest
    from::String
    to::Union{String,Vector{String}}
    subject::String
    bcc::Union{String,Vector{String},Nothing} = nothing
    cc::Union{String,Vector{String},Nothing} = nothing
    scheduled_at::Union{String,Nothing} = nothing
    reply_to::Union{String,Vector{String},Nothing} = nothing
    html::Union{String,Nothing} = nothing
    text::Union{String,Nothing} = nothing
    headers::Union{Dict{String,String},Nothing} = nothing
end

"""
    SendEmailResponse

Resend's answer to an accepted send. `id` names the email in Resend's dashboard,
webhooks, and API.
"""
@kwarg struct SendEmailResponse
    id::String
end

@kwarg struct _BatchEmailResponse
    data::Vector{SendEmailResponse} = SendEmailResponse[]
end

"""
    BounceInfo

Bounce classification attached to an `email.bounced` webhook payload.
`subType` carries Resend's camelCase field (`subtype` is also accepted if present).
"""
@kwarg struct BounceInfo
    type::Union{String,Nothing} = nothing
    subType::Union{String,Nothing} = nothing
    subtype::Union{String,Nothing} = nothing
    message::Union{String,Nothing} = nothing
end

"""
    WebhookEmailData

Email metadata carried in a Resend [`WebhookEvent`](@ref)'s `data` field.
"""
@kwarg struct WebhookEmailData
    email_id::Union{String,Nothing} = nothing
    from::Union{String,Nothing} = nothing
    to::Union{Vector{String},Nothing} = nothing
    subject::Union{String,Nothing} = nothing
    created_at::Union{String,Nothing} = nothing
    bounce::Union{BounceInfo,Nothing} = nothing
end

"""
    WebhookEvent

Parsed envelope of a Resend webhook delivery returned by [`parse_webhook`](@ref).
"""
@kwarg struct WebhookEvent
    type::String = ""
    created_at::Union{String,Nothing} = nothing
    data::Union{WebhookEmailData,Nothing} = nothing
end

"""
    APIError(status, name, message)

Resend refused a request with HTTP `status`. `name` is Resend's error type, such
as `"validation_error"`, `"rate_limit_exceeded"`, or
`"concurrent_idempotent_requests"`; it is empty when the answer did not carry one.
`message` is Resend's explanation, or the answer's text when it is not Resend's
JSON error shape.

A 429 or 5xx can succeed when sent again; send it with the same idempotency key.
See [`is_retryable`](@ref), and `retries` in [`with_resend`](@ref).
"""
struct APIError <: Exception
    status::Int
    name::String
    message::String
end

Base.showerror(io::IO, e::APIError) = print(io, "Resend.APIError (HTTP ", e.status,
    isempty(e.name) ? "" : string(", ", e.name), "): ", e.message)

"""
    is_retryable(e::APIError) -> Bool

Whether `e` is a transient Resend refusal that can succeed if retried with the
same `idempotency_key`: HTTP 408, 425, 429, 5xx, or 409
`concurrent_idempotent_requests` / `resource_locked`.
"""
function is_retryable(e::APIError)::Bool
    return e.status == 408 || e.status == 425 || e.status == 429 || (500 <= e.status < 600) ||
           (e.status == 409 && (e.name == "concurrent_idempotent_requests" || e.name == "resource_locked"))
end

@defaults struct _ErrorBody
    name::Union{String,Nothing} = nothing
    message::Union{String,Nothing} = nothing
end

function _api_error(status::Int, body::String)::APIError
    parsed = try
        JSON.parse(body, _ErrorBody)
    catch
        nothing
    end
    name = parsed === nothing ? nothing : parsed.name
    message = parsed === nothing ? nothing : parsed.message
    text = strip(body)
    fallback = isempty(text) ? "Resend answered HTTP $status" : first(text, 500)
    return APIError(status, something(name, ""),
        message === nothing || isempty(message) ? fallback : message)
end

struct Client
    api_key::String
    base_url::String
    retries::Int
end

const RESEND_CLIENT = ScopedValue{Union{Client,Nothing}}(nothing)

"""
    with_resend(f, api_key; base_url = Resend.API_BASE_URL, retries = 0)

Run `f()` with a client for `api_key`; every [`send_email`](@ref) and
[`send_email_batch`](@ref) inside `f` uses it. `base_url` points the client at
another server, such as a local stub in tests.

`retries` limits the number of extra attempts per send (default zero). Only a
send with a nonblank `idempotency_key` qualifies. HTTP.jl can retry transient
connection failures before the response headers and HTTP 408, 429, 500, 502,
503, or 504. It waits for `Retry-After` on 429 and 503 when the delay is 0 to
$MAX_RETRY_AFTER_SECONDS whole seconds. A 429 without a delay or a response
with a delay the client cannot honor goes straight to the caller. Each send
has a $REQUEST_TIMEOUT_SECONDS-second HTTP deadline including waits.

```julia
Resend.with_resend(ENV["RESEND_API_KEY"]) do
    Resend.send_email(Resend.SendEmailRequest(; from = "Team <team@example.com>",
        to = "player@example.com", subject = "Welcome", text = "Glad you're here."))
end
```
"""
function with_resend(f::F, api_key::String; base_url::String = API_BASE_URL, retries::Int = 0) where {F}
    isempty(strip(api_key)) && throw(ArgumentError("Resend API key is required"))
    occursin(_EMAIL_HEADER_DISALLOWED_CHARS, api_key) &&
        throw(ArgumentError("Resend API key contains invalid control characters"))
    retries >= 0 || throw(ArgumentError("retries can't be negative"))
    @with RESEND_CLIENT => Client(api_key, String(rstrip(base_url, '/')), retries) f()
end

function _get_client()::Client
    client = RESEND_CLIENT[]
    client === nothing && error("No Resend client set. Use `with_resend` to set credentials.")
    return client
end

function _sanitize_subject(subject::String)::String
    cleaned = replace(subject, _EMAIL_SUBJECT_CONTROL_CHARS => "")
    cleaned = replace(cleaned, r"\v+" => " ")
    return replace(cleaned, r"\t+" => " ")
end

function _single_address(value::String)::Bool
    in_quotes = false
    escaped = false
    for c in value
        if escaped
            escaped = false
        elseif c == '\\' && in_quotes
            escaped = true
        elseif c == '"'
            in_quotes = !in_quotes
        elseif !in_quotes && (c == ',' || c == ';')
            return false
        end
    end
    return !in_quotes
end

function _validate_header_value(field::String, value::String)
    occursin(_EMAIL_HEADER_DISALLOWED_CHARS, value) &&
        throw(ArgumentError("Email $field contains invalid control characters"))
    return nothing
end

_validate_address(::String, ::Nothing) = nothing

function _validate_address(field::String, value::String)
    _validate_header_value(field, value)
    _single_address(value) || throw(ArgumentError("Email $field must be a single address"))
    return nothing
end

function _validate_address(field::String, values::Vector{String})
    for value in values
        _validate_address(field, value)
    end
    return nothing
end

_validate_custom_headers(::Nothing) = nothing

function _validate_custom_headers(headers::Dict{String,String})
    for (name, value) in headers
        occursin(_EMAIL_HEADER_NAME_PATTERN, name) ||
            throw(ArgumentError("Invalid email header name"))
        lowercase(name) in _FORBIDDEN_CUSTOM_EMAIL_HEADERS &&
            throw(ArgumentError("Custom email header cannot override envelope header"))
        _validate_header_value("header", value)
    end
    return nothing
end

function _sanitize_request(req::SendEmailRequest)::SendEmailRequest
    _validate_address("from", req.from)
    _validate_address("to", req.to)
    _validate_address("cc", req.cc)
    _validate_address("bcc", req.bcc)
    _validate_address("reply_to", req.reply_to)
    req.scheduled_at === nothing || _validate_header_value("scheduled_at", req.scheduled_at)
    _validate_custom_headers(req.headers)
    # A subject is one line. User-supplied text can hold line breaks (\v matches
    # CR/LF and Unicode line separators) or control characters, so strip controls
    # and flatten line breaks and tabs to spaces.
    subject = _sanitize_subject(req.subject)
    subject == req.subject && return req
    return SendEmailRequest(; from = req.from, to = req.to, subject, bcc = req.bcc,
        cc = req.cc, scheduled_at = req.scheduled_at, reply_to = req.reply_to,
        html = req.html, text = req.text, headers = req.headers)
end

# A callable struct keeps the hook's type concrete through HTTP.jl for juliac.
# Only veto a retry (false) or defer to HTTP.jl (nothing).
struct _RetryRule end

function (::_RetryRule)(_attempt, _err, _request, response)::Union{Bool,Nothing}
    response === nothing && return nothing
    delay = HTTP.header(response, "Retry-After", nothing)
    # A 429 can also mean the daily or monthly quota is exhausted.
    delay === nothing && return response.status == 429 ? false : nothing
    # HTTP.jl honors Retry-After only on 429 and 503. Resend uses whole seconds.
    response.status in (429, 503) || return false
    seconds = tryparse(Int, delay)
    return seconds !== nothing && 0 <= seconds <= MAX_RETRY_AFTER_SECONDS ? nothing : false
end

function _post(path::String, message, idempotency_key::Union{String,Nothing})
    client = _get_client()
    headers = Pair{String,String}[
        "Authorization" => "Bearer $(client.api_key)",
        "Content-Type" => "application/json",
        "Accept" => "application/json",
    ]
    message isa AbstractVector && push!(headers, "X-Batch-Validation" => "strict")
    if idempotency_key !== nothing
        1 <= length(idempotency_key) <= MAX_IDEMPOTENCY_KEY_LENGTH || throw(ArgumentError(
            "Resend idempotency keys are 1 to $MAX_IDEMPOTENCY_KEY_LENGTH characters"))
        occursin(_EMAIL_HEADER_DISALLOWED_CHARS, idempotency_key) &&
            throw(ArgumentError("Resend idempotency key contains invalid control characters"))
        push!(headers, "Idempotency-Key" => idempotency_key)
    end
    # HTTP strips surrounding whitespace from header values. An empty key
    # cannot protect against duplicate delivery if the response is lost.
    retries = idempotency_key === nothing || isempty(strip(idempotency_key)) ? 0 : client.retries
    response = HTTP.request("POST", client.base_url * path, headers,
        JSON.json(message; omit_null = true);
        retry = retries > 0, retries, retry_if = _RetryRule(),
        redirect = false, status_exception = false,
        connect_timeout = CONNECT_TIMEOUT_SECONDS, read_idle_timeout = READ_IDLE_TIMEOUT_SECONDS,
        request_timeout = REQUEST_TIMEOUT_SECONDS)
    body = String(response.body)
    200 <= response.status < 300 || throw(_api_error(Int(response.status), body))
    return body, Int(response.status)
end

"""
    send_email(req::SendEmailRequest; idempotency_key = nothing) -> SendEmailResponse

Send one email. Validates header fields against control-character injection,
flattens line breaks and tabs in `subject`, throws [`APIError`](@ref) when
Resend refuses the request, and throws HTTP.jl's connection or timeout errors
when Resend can't be reached.

Set `retries` in [`with_resend`](@ref) to retry sends with a nonblank key.
A send whose answer was lost may still have gone out, so retry with the same
`idempotency_key` (1 to 256 characters): for 24 hours Resend answers a repeated key with
the first send's answer instead of sending again, and refuses the key with a different
email (HTTP 409).
"""
function send_email(req::SendEmailRequest;
                    idempotency_key::Union{String,Nothing} = nothing)::SendEmailResponse
    body, _ = _post("/emails", _sanitize_request(req), idempotency_key)
    return JSON.parse(body, SendEmailResponse)
end

"""
    send_email_batch(reqs::AbstractVector{SendEmailRequest}; idempotency_key = nothing) -> Vector{SendEmailResponse}

Send up to [`MAX_BATCH_SIZE`](@ref) (100) emails in a single Resend batch API
call (`POST /emails/batch`) using strict batch validation
(`X-Batch-Validation: strict`), so either every email in `reqs` is accepted or
Resend rejects the whole batch with [`APIError`](@ref) without sending any item.
Returns an empty vector without making a request when `reqs` is empty.

Every request is validated and its subject sanitized just like [`send_email`](@ref).
The same retry rules apply, with one `idempotency_key` for the entire batch.
"""
function send_email_batch(reqs::AbstractVector{SendEmailRequest};
                          idempotency_key::Union{String,Nothing} = nothing)::Vector{SendEmailResponse}
    isempty(reqs) && return SendEmailResponse[]
    length(reqs) <= MAX_BATCH_SIZE || throw(ArgumentError(
        "Resend email batches accept at most $MAX_BATCH_SIZE emails"))
    sanitized = SendEmailRequest[_sanitize_request(r) for r in reqs]
    body, status = _post("/emails/batch", sanitized, idempotency_key)
    parsed = JSON.parse(body, _BatchEmailResponse)
    length(parsed.data) == length(sanitized) || throw(APIError(
        status, "invalid_batch_response",
        "Resend batch returned $(length(parsed.data)) ids for $(length(sanitized)) emails"))
    any(r -> isempty(strip(r.id)), parsed.data) && throw(APIError(
        status, "invalid_batch_response", "Resend returned an empty email id"))
    return parsed.data
end

# Use a concrete byte buffer for trimmed executables. Each character adds six
# bits, leaving at most six unused bits after a byte is emitted.
const _B64_DIGITS = let digits = fill(Int8(-1), 128)
    for (i, c) in enumerate("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
        digits[Int(c) + 1] = Int8(i - 1)
    end
    Tuple(digits)
end

function _base64_decode(s::AbstractString)::Union{Vector{UInt8},Nothing}
    n = ncodeunits(s)
    n == 0 && return nothing
    padding = endswith(s, "==") ? 2 : Int(endswith(s, "="))
    padding > 0 && n % 4 != 0 && return nothing
    digits = n - padding
    digits % 4 == 1 && return nothing
    out = UInt8[]
    sizehint!(out, digits - cld(digits, 4))
    bits = 0
    buffer = UInt16(0)
    for i in 1:digits
        c = codeunit(s, i)
        digit = c < 128 ? _B64_DIGITS[Int(c) + 1] : Int8(-1)
        digit < 0 && return nothing
        buffer = (buffer << 6) | UInt16(digit)
        bits += 6
        if bits >= 8
            bits -= 8
            push!(out, UInt8(buffer >> bits))
            buffer &= (UInt16(1) << bits) - UInt16(1)
        end
    end
    return iszero(buffer) ? out : nothing
end

# Constant-time comparison so timing does not reveal where a guess first differs.
function _equal_bytes(a::AbstractVector{UInt8}, b::AbstractVector{UInt8})::Bool
    length(a) == length(b) || return false
    diff = 0x00
    for i in eachindex(a, b)
        diff |= a[i] ⊻ b[i]
    end
    return diff == 0x00
end

"""
    verify_webhook(body, svix_id, svix_timestamp, svix_signature, secret; now_unix, max_skew) -> Bool
    verify_webhook(req::HTTP.Request, secret; now_unix, max_skew) -> Bool

Verify a Resend (Svix / Standard Webhooks) HMAC-SHA256 webhook signature.
`secret` must start with `whsec_` followed by the Base64-encoded signing key.
`svix_signature` may carry multiple space-separated versioned signatures (for
example during secret rotation); verification succeeds when any `v1,` entry
matches in constant time and `svix_timestamp` is within `max_skew` seconds
(default [`WEBHOOK_MAX_SKEW_SECONDS`](@ref), 300) of `now_unix`. `body` is left
unchanged.
"""
function verify_webhook(body::AbstractVector{UInt8}, svix_id::AbstractString,
                        svix_timestamp::AbstractString,
                        svix_signature::AbstractString,
                        secret::AbstractString;
                        now_unix::Integer = round(Int64, time()),
                        max_skew::Integer = WEBHOOK_MAX_SKEW_SECONDS)::Bool
    max_skew >= 0 && typemin(Int64) <= now_unix <= typemax(Int64) || return false
    id, timestamp, signature = svix_id, svix_timestamp, svix_signature
    startswith(secret, "whsec_") || return false
    (isempty(id) || isempty(timestamp) || isempty(signature)) && return false
    sent_at = tryparse(Int64, timestamp)
    sent_at === nothing && return false
    abs(Int128(now_unix) - Int128(sent_at)) <= max_skew || return false
    key = _base64_decode(chopprefix(secret, "whsec_"))
    (key === nothing || isempty(key)) && return false
    signed = Vector{UInt8}(codeunits(string(id, '.', timestamp, '.')))
    append!(signed, body)
    expected = SHA.hmac_sha256(key, signed)
    matched = false
    for token in eachsplit(signature, ' '; keepempty = false)
        # A padded 32-byte signature is 44 characters, plus the version.
        ncodeunits(token) == 47 && startswith(token, "v1,") || continue
        supplied = _base64_decode(chopprefix(token, "v1,"))
        supplied === nothing && continue
        matched |= _equal_bytes(supplied, expected)
    end
    return matched
end

function verify_webhook(body::AbstractString, svix_id::AbstractString,
                        svix_timestamp::AbstractString,
                        svix_signature::AbstractString,
                        secret::AbstractString;
                        now_unix::Integer = round(Int64, time()),
                        max_skew::Integer = WEBHOOK_MAX_SKEW_SECONDS)::Bool
    return verify_webhook(codeunits(String(body)), svix_id, svix_timestamp,
        svix_signature, secret; now_unix, max_skew)
end

function verify_webhook(req::HTTP.Request, secret::AbstractString;
                        now_unix::Integer = round(Int64, time()),
                        max_skew::Integer = WEBHOOK_MAX_SKEW_SECONDS)::Bool
    body = req.body
    body isa HTTP.BytesBody || return false
    return verify_webhook(Vector{UInt8}(body), HTTP.header(req, "svix-id", ""),
        HTTP.header(req, "svix-timestamp", ""), HTTP.header(req, "svix-signature", ""),
        secret; now_unix, max_skew)
end

"""
    parse_webhook(body) -> WebhookEvent

Parse a Resend webhook JSON payload that [`verify_webhook`](@ref) accepted.
Accepts raw bytes, a `String`, an `HTTP.BytesBody`, or an `HTTP.Request`.
`body` is left unchanged.
"""
parse_webhook(body::AbstractVector{UInt8})::WebhookEvent =
    JSON.parse(String(Vector{UInt8}(body)), WebhookEvent)
parse_webhook(body::AbstractString)::WebhookEvent =
    JSON.parse(String(body), WebhookEvent)
parse_webhook(body::HTTP.BytesBody)::WebhookEvent =
    JSON.parse(String(Vector{UInt8}(body)), WebhookEvent)
parse_webhook(req::HTTP.Request)::WebhookEvent =
    parse_webhook(req.body)

end # module Resend
