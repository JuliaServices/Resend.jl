"""
    Resend

Sends email through Resend's API (`POST /emails` and `POST /emails/batch`) and
verifies and parses Resend's Standard Webhooks (Svix) deliveries. Requests and
answers are typed structs, a refused request throws [`APIError`](@ref) with
Resend's status and message, and an idempotency key makes a repeated send safe.

Requests use the client that [`with_resend`](@ref) sets for a block of code.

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
See [`is_retryable`](@ref).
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
end

const RESEND_CLIENT = ScopedValue{Union{Client,Nothing}}(nothing)

"""
    with_resend(f, api_key; base_url = Resend.API_BASE_URL)

Run `f()` with a client for `api_key`; every [`send_email`](@ref) and
[`send_email_batch`](@ref) inside `f` uses it. `base_url` points the client at
another server, such as a local stub in tests.

```julia
Resend.with_resend(ENV["RESEND_API_KEY"]) do
    Resend.send_email(Resend.SendEmailRequest(; from = "Team <team@example.com>",
        to = "player@example.com", subject = "Welcome", text = "Glad you're here."))
end
```
"""
function with_resend(f::F, api_key::String; base_url::String = API_BASE_URL) where {F}
    occursin(_EMAIL_HEADER_DISALLOWED_CHARS, api_key) &&
        throw(ArgumentError("Resend API key contains invalid control characters"))
    @with RESEND_CLIENT => Client(api_key, base_url) f()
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

function _has_unquoted_separator(value::String)::Bool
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
            return true
        end
    end
    return false
end

function _validate_header_value(field::String, value::String)
    occursin(_EMAIL_HEADER_DISALLOWED_CHARS, value) &&
        throw(ArgumentError(("Email " * field) * " contains invalid control characters"))
    return nothing
end

_validate_email_field(::String, ::Nothing; check_single_address::Bool = false) = nothing

function _validate_email_field(field::String, value::String; check_single_address::Bool = false)
    _validate_header_value(field, value)
    if check_single_address && _has_unquoted_separator(value)
        throw(ArgumentError(("Email " * field) * " must be a single address"))
    end
    return nothing
end

function _validate_email_field(field::String, values::Vector{String}; check_single_address::Bool = false)
    for value in values
        _validate_email_field(field, value; check_single_address)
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
    _validate_email_field("from", req.from; check_single_address = false)
    _validate_email_field("to", req.to; check_single_address = true)
    _validate_email_field("cc", req.cc; check_single_address = true)
    _validate_email_field("bcc", req.bcc; check_single_address = true)
    _validate_email_field("reply_to", req.reply_to; check_single_address = true)
    _validate_email_field("scheduled_at", req.scheduled_at; check_single_address = false)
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

function _build_headers(client::Client, idempotency_key::Union{String,Nothing};
                        batch_validation::Union{String,Nothing} = nothing)::Vector{Pair{String,String}}
    headers = Pair{String,String}[
        "Authorization" => "Bearer $(client.api_key)",
        "Content-Type" => "application/json",
        "Accept" => "application/json",
    ]
    if batch_validation !== nothing
        push!(headers, "X-Batch-Validation" => batch_validation)
    end
    if idempotency_key !== nothing
        1 <= length(idempotency_key) <= MAX_IDEMPOTENCY_KEY_LENGTH || throw(ArgumentError(
            "Resend idempotency keys are 1 to $MAX_IDEMPOTENCY_KEY_LENGTH characters"))
        occursin(_EMAIL_HEADER_DISALLOWED_CHARS, idempotency_key) &&
            throw(ArgumentError("Resend idempotency key contains invalid control characters"))
        push!(headers, "Idempotency-Key" => idempotency_key)
    end
    return headers
end

"""
    send_email(req::SendEmailRequest; idempotency_key = nothing) -> SendEmailResponse

Send one email. Validates header fields against control-character injection,
flattens line breaks and tabs in `subject`, throws [`APIError`](@ref) when
Resend refuses the request, and throws HTTP.jl's connection or timeout errors
when Resend can't be reached.

The call never sends the request twice. A send whose answer was lost may still
have gone out, so retry with the same `idempotency_key` (1 to 256 characters):
for 24 hours Resend answers a repeated key with the first send's answer instead
of sending again, and refuses the key with a different email (HTTP 409).
"""
function send_email(req::SendEmailRequest;
                    idempotency_key::Union{String,Nothing} = nothing)::SendEmailResponse
    sanitized = _sanitize_request(req)
    client = _get_client()
    headers = _build_headers(client, idempotency_key)
    # HTTP.jl resends a request that carries an Idempotency-Key unless retry = false.
    # Without redirect = false it would send the API key on to a redirect's host.
    response = HTTP.request("POST", rstrip(client.base_url, '/') * "/emails", headers,
        JSON.json(sanitized; omit_null = true);
        retry = false, redirect = false, status_exception = false,
        connect_timeout = CONNECT_TIMEOUT_SECONDS, read_idle_timeout = READ_IDLE_TIMEOUT_SECONDS)
    body = String(response.body)
    200 <= response.status < 300 || throw(_api_error(Int(response.status), body))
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
The call never retries on its own; pass `idempotency_key` (1 to 256 characters)
to make caller-driven retries safe.
"""
function send_email_batch(reqs::AbstractVector{SendEmailRequest};
                          idempotency_key::Union{String,Nothing} = nothing)::Vector{SendEmailResponse}
    isempty(reqs) && return SendEmailResponse[]
    length(reqs) <= MAX_BATCH_SIZE || throw(ArgumentError(
        "Resend email batches accept at most $MAX_BATCH_SIZE emails"))
    sanitized = SendEmailRequest[_sanitize_request(r) for r in reqs]
    client = _get_client()
    headers = _build_headers(client, idempotency_key; batch_validation = "strict")
    response = HTTP.request("POST", rstrip(client.base_url, '/') * "/emails/batch", headers,
        JSON.json(sanitized; omit_null = true);
        retry = false, redirect = false, status_exception = false,
        connect_timeout = CONNECT_TIMEOUT_SECONDS, read_idle_timeout = READ_IDLE_TIMEOUT_SECONDS)
    body = String(response.body)
    200 <= response.status < 300 || throw(_api_error(Int(response.status), body))
    parsed = JSON.parse(body, _BatchEmailResponse)
    length(parsed.data) == length(sanitized) || throw(APIError(
        Int(response.status), "invalid_batch_response",
        "Resend batch returned $(length(parsed.data)) ids for $(length(sanitized)) emails"))
    return parsed.data
end

# Pure byte-level RFC 4648 Base64 codec: avoids Base64.Base64EncodePipe/DecodePipe
# whose abstract `IO` field fails `juliac --trim=safe` on Julia 1.14.
const _B64_ALPHABET = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

function _base64_encode(bytes::AbstractVector{UInt8})::String
    n = length(bytes)
    n == 0 && return ""
    out = Vector{UInt8}(undef, ((n + 2) ÷ 3) * 4)
    i = 1
    j = 1
    while i + 2 <= n
        v = (UInt32(bytes[i]) << 16) | (UInt32(bytes[i + 1]) << 8) | UInt32(bytes[i + 2])
        out[j]     = _B64_ALPHABET[((v >> 18) & 0x3f) + 1]
        out[j + 1] = _B64_ALPHABET[((v >> 12) & 0x3f) + 1]
        out[j + 2] = _B64_ALPHABET[((v >> 6)  & 0x3f) + 1]
        out[j + 3] = _B64_ALPHABET[(v & 0x3f) + 1]
        i += 3
        j += 4
    end
    rem = n - i + 1
    if rem == 1
        v = UInt32(bytes[i]) << 16
        out[j]     = _B64_ALPHABET[((v >> 18) & 0x3f) + 1]
        out[j + 1] = _B64_ALPHABET[((v >> 12) & 0x3f) + 1]
        out[j + 2] = UInt8('=')
        out[j + 3] = UInt8('=')
    elseif rem == 2
        v = (UInt32(bytes[i]) << 16) | (UInt32(bytes[i + 1]) << 8)
        out[j]     = _B64_ALPHABET[((v >> 18) & 0x3f) + 1]
        out[j + 1] = _B64_ALPHABET[((v >> 12) & 0x3f) + 1]
        out[j + 2] = _B64_ALPHABET[((v >> 6)  & 0x3f) + 1]
        out[j + 3] = UInt8('=')
    end
    return String(out)
end

@inline function _b64_val(b::UInt8)::Int
    UInt8('A') <= b <= UInt8('Z') && return Int(b - UInt8('A'))
    UInt8('a') <= b <= UInt8('z') && return Int(b - UInt8('a')) + 26
    UInt8('0') <= b <= UInt8('9') && return Int(b - UInt8('0')) + 52
    b == UInt8('+') && return 62
    b == UInt8('/') && return 63
    return -1
end

function _base64_decode(s::AbstractString)::Union{Vector{UInt8},Nothing}
    raw = codeunits(String(s))
    n = length(raw)
    (n == 0 || n % 4 == 1) && return nothing
    # Allow standard padded Base64 as well as unpadded secrets (length % 4 in (2, 3)).
    pad = if n % 4 == 0
        raw[n] == UInt8('=') ? (raw[n - 1] == UInt8('=') ? 2 : 1) : 0
    elseif n % 4 == 2
        2
    else
        1
    end
    full_groups = n ÷ 4
    data_len = n % 4 == 0 ? full_groups * 3 - pad : full_groups * 3 + (3 - pad)
    out = Vector{UInt8}(undef, data_len)
    i = 1
    j = 1
    limit = n % 4 == 0 && pad > 0 ? n - 4 : full_groups * 4
    while i <= limit
        a = _b64_val(raw[i])
        b = _b64_val(raw[i + 1])
        c = _b64_val(raw[i + 2])
        d = _b64_val(raw[i + 3])
        (a < 0 || b < 0 || c < 0 || d < 0) && return nothing
        out[j]     = UInt8((a << 2) | (b >> 4))
        out[j + 1] = UInt8(((b & 0x0f) << 4) | (c >> 2))
        out[j + 2] = UInt8(((c & 0x03) << 6) | d)
        i += 4
        j += 3
    end
    if pad == 2
        a = _b64_val(raw[i])
        b = _b64_val(raw[i + 1])
        (a < 0 || b < 0) && return nothing
        if n % 4 == 0 && (raw[i + 2] != UInt8('=') || raw[i + 3] != UInt8('='))
            return nothing
        end
        (b & 0x0f) == 0 || return nothing
        out[j] = UInt8((a << 2) | (b >> 4))
    elseif pad == 1
        a = _b64_val(raw[i])
        b = _b64_val(raw[i + 1])
        c = _b64_val(raw[i + 2])
        (a < 0 || b < 0 || c < 0) && return nothing
        if n % 4 == 0 && raw[i + 3] != UInt8('=')
            return nothing
        end
        (c & 0x03) == 0 || return nothing
        out[j]     = UInt8((a << 2) | (b >> 4))
        out[j + 1] = UInt8(((b & 0x0f) << 4) | (c >> 2))
    end
    return out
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
    max_skew < 0 && return false
    id = strip(svix_id)
    ts_str = strip(svix_timestamp)
    sig = strip(svix_signature)
    sec = strip(secret)
    (isempty(id) || isempty(ts_str) || isempty(sig) || isempty(sec)) && return false
    startswith(sec, "whsec_") || return false
    sent_at = tryparse(Int64, ts_str)
    sent_at === nothing && return false
    abs(Int128(now_unix) - Int128(sent_at)) <= Int128(max_skew) || return false
    key = _base64_decode(chopprefix(sec, "whsec_"))
    (key === nothing || isempty(key)) && return false
    prefix = Vector{UInt8}(codeunits(((String(id) * ".") * String(ts_str)) * "."))
    signed = Vector{UInt8}(undef, length(prefix) + length(body))
    copyto!(signed, 1, prefix, 1, length(prefix))
    copyto!(signed, length(prefix) + 1, body, 1, length(body))
    expected = Vector{UInt8}(codeunits("v1," * _base64_encode(SHA.hmac_sha256(key, signed))))
    matched = false
    for token in split(sig, ' '; keepempty = false)
        startswith(token, "v1,") || continue
        if _equal_bytes(Vector{UInt8}(codeunits(token)), expected)
            matched = true
        end
    end
    return matched
end

function verify_webhook(body::AbstractString, svix_id::AbstractString,
                        svix_timestamp::AbstractString,
                        svix_signature::AbstractString,
                        secret::AbstractString;
                        now_unix::Integer = round(Int64, time()),
                        max_skew::Integer = WEBHOOK_MAX_SKEW_SECONDS)::Bool
    return verify_webhook(Vector{UInt8}(codeunits(String(body))), svix_id, svix_timestamp,
        svix_signature, secret; now_unix, max_skew)
end

function verify_webhook(req::HTTP.Request, secret::AbstractString;
                        now_unix::Integer = round(Int64, time()),
                        max_skew::Integer = WEBHOOK_MAX_SKEW_SECONDS)::Bool
    return verify_webhook(Vector{UInt8}(req.body), HTTP.header(req, "svix-id", ""),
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
    parse_webhook(Vector{UInt8}(body))
parse_webhook(req::HTTP.Request)::WebhookEvent =
    parse_webhook(Vector{UInt8}(req.body))

end # module Resend
