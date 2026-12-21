# Compiled with `juliac --trim=safe` in CI to check that sending, batching,
# error parsing, and webhook verification stay trim-safe. The sends go to a
# closed local port, so they fail to connect and nothing reaches Resend.
using Resend

function send_one()::Bool
    request = Resend.SendEmailRequest(; from = "Team <team@example.com>",
        to = ["a@example.com", "b@example.com"], subject = "Hello\nWorld", text = "Hi there.",
        html = "<p>Hi there.</p>", reply_to = "coach@example.com",
        scheduled_at = "in 1 hour", headers = Dict("X-Entity-Ref-ID" => "42"))
    try
        Resend.send_email(request; idempotency_key = "trim-1")
        println(Core.stdout, "send_email: unexpected answer")
        return false
    catch e
        e isa Resend.APIError && rethrow()
        println(Core.stdout, "send_email to a closed port failed: ", nameof(typeof(e)))
        return true
    end
end

function send_batch()::Bool
    reqs = [Resend.SendEmailRequest(; from = "Team <team@example.com>",
        to = "a@example.com", subject = "Batch", text = "Hi.")]
    try
        Resend.send_email_batch(reqs; idempotency_key = "trim-batch-1")
        println(Core.stdout, "send_email_batch: unexpected answer")
        return false
    catch e
        e isa Resend.APIError && rethrow()
        println(Core.stdout, "send_email_batch to a closed port failed: ", nameof(typeof(e)))
        return true
    end
end

function check_webhooks()::Bool
    raw_key = Vector{UInt8}(codeunits("0123456789abcdef0123456789abcdef"))
    secret = "whsec_" * Resend.Base64.base64encode(raw_key)
    body = Vector{UInt8}(codeunits("{\"type\":\"email.bounced\",\"data\":{\"email_id\":\"em_1\",\"to\":[\"a@example.com\"],\"bounce\":{\"type\":\"Permanent\",\"subType\":\"General\"}}}"))
    id = "msg_trim_1"
    ts = "1700000000"
    prefix = Vector{UInt8}(codeunits(string(id, '.', ts, '.')))
    signed = Vector{UInt8}(undef, length(prefix) + length(body))
    copyto!(signed, 1, prefix, 1, length(prefix))
    copyto!(signed, length(prefix) + 1, body, 1, length(body))
    sig = "v1," * Resend.Base64.base64encode(Resend.SHA.hmac_sha256(raw_key, signed))
    verified = Resend.verify_webhook(body, id, ts, sig, secret; now_unix = Int64(1700000000))
    req = Resend.HTTP.Request("POST", "/webhooks/resend",
        ["svix-id" => id, "svix-timestamp" => ts, "svix-signature" => sig], copy(body))
    req_verified = Resend.verify_webhook(req, secret; now_unix = Int64(1700000000))
    event = Resend.parse_webhook(req.body)
    return verified && req_verified && event.type == "email.bounced" &&
           event.data !== nothing && event.data.email_id == "em_1"
end

function (@main)(args::Vector{String})::Cint
    failed = Resend.with_resend(send_one, "re_trim"; base_url = "http://127.0.0.1:1")
    batch_failed = Resend.with_resend(send_batch, "re_trim"; base_url = "http://127.0.0.1:1")
    err = Resend._api_error(422,
        "{\"statusCode\":422,\"name\":\"validation_error\",\"message\":\"Invalid `to` field.\"}")
    parsed = err.status == 422 && err.name == "validation_error" &&
             err.message == "Invalid `to` field." && !Resend.is_retryable(err) &&
             Resend.is_retryable(Resend.APIError(429, "rate_limit_exceeded", "slow down"))
    webhooks_ok = check_webhooks()
    println(Core.stdout, "APIError parsed: ", parsed, ", webhooks ok: ", webhooks_ok)
    return failed && batch_failed && parsed && webhooks_ok ? 0 : 1
end
