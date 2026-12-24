using Base64, HTTP, JSON, Resend, SHA, Sockets, Test

const KEY = "re_test_key"

function free_port()
    port, listener = Sockets.listenany(Sockets.localhost, 0)
    close(listener)
    return Int(port)
end

# Runs `f(seen)` inside `with_resend`, pointed at a local server that answers every
# request with `answer(req)` (a status, a body, and any more headers) and records each
# request in `seen`.
function with_stub(f, answer; retries = 0, server_kwargs...)
    port = free_port()
    seen = NamedTuple[]
    server = HTTP.serve!("127.0.0.1", port; server_kwargs...) do req
        headers = Dict(name => HTTP.header(req, name, "") for name in
            ("Authorization", "Content-Type", "Idempotency-Key", "X-Batch-Validation"))
        push!(seen, (; method = req.method, target = req.target, body = String(req.body), headers))
        status, body, extra_headers... = answer(req)
        return HTTP.Response(status, ["Content-Type" => "application/json", extra_headers...], body)
    end
    try
        return Resend.with_resend(() -> f(seen), KEY; base_url = "http://127.0.0.1:$port", retries)
    finally
        close(server)
    end
end

accepted(req) = (200, """{"id":"email_1","extra":"ignored"}""")

hello(; kwargs...) = Resend.SendEmailRequest(; from = "Team <team@example.com>",
    to = "player@example.com", subject = "Hello", text = "Hi there.", kwargs...)

caught(f) = try f(); nothing catch e; e end

function sign_svix(secret::String, id::String, ts::String, body::Vector{UInt8})
    key = Base64.base64decode(chopprefix(secret, "whsec_"))
    payload = vcat(Vector{UInt8}(codeunits("$(id).$(ts).")), body)
    return "v1," * Base64.base64encode(SHA.hmac_sha256(key, payload))
end

@testset "Resend" begin
    @testset "send_email posts the request as JSON and parses the answer" begin
        with_stub(accepted) do seen
            response = Resend.send_email(hello(; html = "<p>Hi there.</p>",
                cc = ["a@example.com", "b@example.com"], reply_to = "coach@example.com",
                scheduled_at = "2026-11-14T09:00:00Z", headers = Dict("X-Entity-Ref-ID" => "42")))
            @test response isa Resend.SendEmailResponse
            @test response.id == "email_1"
            request = only(seen)
            @test request.method == "POST"
            @test request.target == "/emails"
            @test request.headers["Authorization"] == "Bearer $KEY"
            @test request.headers["Content-Type"] == "application/json"
            @test request.headers["Idempotency-Key"] == ""
            @test JSON.parse(request.body) == Dict(
                "from" => "Team <team@example.com>", "to" => "player@example.com",
                "subject" => "Hello", "text" => "Hi there.", "html" => "<p>Hi there.</p>",
                "cc" => ["a@example.com", "b@example.com"], "reply_to" => "coach@example.com",
                "scheduled_at" => "2026-11-14T09:00:00Z",
                "headers" => Dict("X-Entity-Ref-ID" => "42"))
        end
    end

    @testset "a base URL with a path or trailing slash keeps it" begin
        port = free_port()
        targets = String[]
        server = HTTP.serve!("127.0.0.1", port) do req
            push!(targets, req.target)
            HTTP.Response(200, """{"id":"email_2"}""")
        end
        try
            Resend.with_resend(KEY; base_url = "http://127.0.0.1:$port/resend/") do
                @test Resend.send_email(hello()).id == "email_2"
            end
        finally
            close(server)
        end
        @test targets == ["/resend/emails"]
    end

    @testset "the idempotency key goes in the Idempotency-Key header" begin
        with_stub(accepted) do seen
            Resend.send_email(hello(); idempotency_key = "welcome-player-42")
            @test only(seen).headers["Idempotency-Key"] == "welcome-player-42"
        end
        with_stub(accepted) do seen
            @test_throws ArgumentError Resend.send_email(hello(); idempotency_key = "")
            @test_throws ArgumentError Resend.send_email(hello(); idempotency_key = "k"^257)
            @test_throws ArgumentError Resend.send_email(hello(); idempotency_key = "bad\r\nkey")
            Resend.send_email(hello(); idempotency_key = "k"^256)
            @test length(seen) == 1
        end
    end

    @testset "request sanitization prevents header injection and flattens subjects" begin
        with_stub(accepted) do seen
            # Subjects flatten CR/LF, Unicode line separators, and tabs, and strip controls/bidi.
            Resend.send_email(hello(; subject = "Spring\r\nLeague\u2028Update\t\u202e2026\x07"))
            @test JSON.parse(only(seen).body)["subject"] == "Spring League Update 2026"
        end
        with_stub(accepted) do seen
            # Quoted comma in display name is valid RFC 5322.
            Resend.send_email(hello(; from = "\"Acme, Inc.\" <team@example.com>",
                to = "\"Doe, Jane\" <jane@example.com>"))
            @test length(seen) == 1
        end
        with_stub(accepted) do seen
            @test_throws ArgumentError Resend.send_email(hello(; from = "Team\r\nBcc: evil@example.com"))
            @test_throws ArgumentError Resend.send_email(hello(; to = "a@example.com\nb@example.com"))
            @test_throws ArgumentError Resend.send_email(hello(; from = "a@example.com, b@example.com"))
            @test_throws ArgumentError Resend.send_email(hello(; to = "\"Jane <jane@example.com>"))
            @test_throws ArgumentError Resend.send_email(hello(; to = "a@example.com, b@example.com"))
            @test_throws ArgumentError Resend.send_email(hello(; to = "a@example.com; b@example.com"))
            @test_throws ArgumentError Resend.send_email(hello(; cc = ["ok@example.com", "bad\r@example.com"]))
            @test_throws ArgumentError Resend.send_email(hello(; bcc = "a@example.com, b@example.com"))
            @test_throws ArgumentError Resend.send_email(hello(; reply_to = "coach@example.com\r\nX-Bad: 1"))
            @test_throws ArgumentError Resend.send_email(hello(; scheduled_at = "in 1 hour\n"))
            @test_throws ArgumentError Resend.send_email(hello(; headers = Dict("Bad Header" => "1")))
            @test_throws ArgumentError Resend.send_email(hello(; headers = Dict("Bcc" => "evil@example.com")))
            @test_throws ArgumentError Resend.send_email(hello(; headers = Dict("X-Ref" => "val\r\nInject: 1")))
            @test isempty(seen)
        end
        @test_throws ArgumentError Resend.with_resend(() -> nothing, "re_bad\r\nkey")
    end

    @testset "send_email_batch sends up to 100 emails with strict validation" begin
        with_stub(req -> (200, """{"data":[{"id":"e1"},{"id":"e2"}]}""")) do seen
            @test Resend.send_email_batch(Resend.SendEmailRequest[]) == Resend.SendEmailResponse[]
            @test isempty(seen)

            reqs = [
                hello(; to = "a@example.com", subject = "One\nLine"),
                hello(; to = "b@example.com", subject = "Two"),
            ]
            responses = Resend.send_email_batch(reqs; idempotency_key = "batch-1")
            @test length(responses) == 2
            @test responses[1].id == "e1"
            @test responses[2].id == "e2"

            request = only(seen)
            @test request.method == "POST"
            @test request.target == "/emails/batch"
            @test request.headers["Authorization"] == "Bearer $KEY"
            @test request.headers["X-Batch-Validation"] == "strict"
            @test request.headers["Idempotency-Key"] == "batch-1"
            payload = JSON.parse(request.body)
            @test length(payload) == 2
            @test payload[1]["subject"] == "One Line"
            @test payload[2]["to"] == "b@example.com"
        end

        with_stub(req -> (200, """{"data":[{"id":"e1"}]}""")) do seen
            err = caught(() -> Resend.send_email_batch([hello(), hello()]))
            @test err isa Resend.APIError
            @test err.name == "invalid_batch_response"
        end

        with_stub(req -> (200, """{"data":[{"id":""}]}""")) do seen
            err = caught(() -> Resend.send_email_batch([hello()]))
            @test err isa Resend.APIError && err.name == "invalid_batch_response"
            @test length(seen) == 1
        end
        with_stub(req -> (422, """{"name":"validation_error","message":"Bad batch item"}""")) do seen
            err = caught(() -> Resend.send_email_batch([hello()]))
            @test err isa Resend.APIError
            @test err.status == 422
            @test err.name == "validation_error"
            @test !Resend.is_retryable(err)
        end

        with_stub(accepted) do seen
            too_many = [hello() for _ in 1:(Resend.MAX_BATCH_SIZE + 1)]
            @test_throws ArgumentError Resend.send_email_batch(too_many)
            @test_throws ArgumentError Resend.send_email_batch([hello(; to = "bad\r\n@example.com")])
            @test isempty(seen)
        end
    end

    @testset "a refused request throws APIError with Resend's status and message" begin
        refusal = """{"statusCode":422,"name":"validation_error","message":"Invalid `to` field."}"""
        with_stub(req -> (422, refusal)) do seen
            err = caught(() -> Resend.send_email(hello()))
            @test err isa Resend.APIError
            @test err.status == 422
            @test err.name == "validation_error"
            @test err.message == "Invalid `to` field."
            @test sprint(showerror, err) ==
                "Resend.APIError (HTTP 422, validation_error): Invalid `to` field."
        end
        with_stub(req -> (500, "upstream exploded")) do seen
            err = caught(() -> Resend.send_email(hello()))
            @test err isa Resend.APIError
            @test (err.status, err.name, err.message) == (500, "", "upstream exploded")
            @test sprint(showerror, err) == "Resend.APIError (HTTP 500): upstream exploded"
        end
        with_stub(req -> (502, "")) do seen
            @test caught(() -> Resend.send_email(hello())).message == "Resend answered HTTP 502"
        end
    end

    @testset "is_retryable classifies transient Resend APIError responses" begin
        @test Resend.is_retryable(Resend.APIError(408, "", "timeout"))
        @test Resend.is_retryable(Resend.APIError(425, "", "too early"))
        @test Resend.is_retryable(Resend.APIError(429, "rate_limit_exceeded", "slow down"))
        @test Resend.is_retryable(Resend.APIError(500, "internal_server_error", "oops"))
        @test Resend.is_retryable(Resend.APIError(503, "", "unavailable"))
        @test Resend.is_retryable(Resend.APIError(409, "concurrent_idempotent_requests", "in flight"))
        @test Resend.is_retryable(Resend.APIError(409, "resource_locked", "locked"))
        @test !Resend.is_retryable(Resend.APIError(409, "invalid_idempotent_request", "different payload"))
        @test !Resend.is_retryable(Resend.APIError(400, "validation_error", "bad"))
        @test !Resend.is_retryable(Resend.APIError(401, "invalid_api_key", "unauthorized"))
        @test !Resend.is_retryable(Resend.APIError(422, "validation_error", "bad"))
    end

    @testset "verify_webhook and parse_webhook handle Standard Webhooks (Svix) deliveries" begin
        secret = "whsec_" * Base64.base64encode(Vector{UInt8}("0123456789abcdef0123456789abcdef"))
        rotated_secret = "whsec_" * Base64.base64encode(Vector{UInt8}("fedcba9876543210fedcba9876543210"))
        body_str = """{"type":"email.bounced","created_at":"2026-11-14T09:00:00Z","data":{"email_id":"em_123","from":"Team <team@example.com>","to":["player@example.com"],"subject":"Hello","bounce":{"type":"Permanent","subType":"General","message":"Mailbox full"}}}"""
        body = Vector{UInt8}(codeunits(body_str))
        id = "msg_01JABC"
        now_unix = Int64(1_700_000_000)
        ts = string(now_unix)
        sig = sign_svix(secret, id, ts, body)
        old_sig = sign_svix(rotated_secret, id, ts, body)

        @test Resend.verify_webhook(body, id, ts, sig, secret; now_unix)
        @test Resend.verify_webhook(body_str, id, ts, sig, secret; now_unix)
        # Unpadded Base64 secret and arbitrary lengths (mod 3 == 0, 1, 2) round-trip cleanly.
        @test Resend.verify_webhook(body, id, ts, sig, rstrip(secret, '='); now_unix)
        for sample in (UInt8[], UInt8[0x01], UInt8[0x01, 0x02], UInt8[0x01, 0x02, 0x03], Vector{UInt8}(0x00:0xff))
            enc = Base64.base64encode(sample)
            if !isempty(sample)
                @test Resend._base64_decode(enc) == sample
                @test Resend._base64_decode(rstrip(enc, '=')) == sample
            end
        end
        @test Resend._base64_decode("A") === nothing
        @test Resend._base64_decode("AB==") === nothing  # non-canonical trailing bits
        @test Resend._base64_decode("A=AA") === nothing  # misplaced padding
        # Body is not mutated.
        @test String(copy(body)) == body_str
        # Secret rotation: multiple space-separated signatures, any valid v1 matches.
        @test Resend.verify_webhook(body, id, ts, "$(old_sig) $(sig)", secret; now_unix)
        @test Resend.verify_webhook(body, id, ts, "v2,ignored $(sig)", secret; now_unix)
        # HTTP.Request overload reads svix-* headers and leaves req.body readable.
        req = HTTP.Request("POST", "/webhooks/resend",
            ["svix-id" => id, "svix-timestamp" => ts, "svix-signature" => sig], copy(body))
        @test Resend.verify_webhook(req, secret; now_unix)
        @test Resend.parse_webhook(req.body).data.email_id == "em_123"
        @test Resend.parse_webhook(req).type == "email.bounced"

        # Rejection cases: wrong secret, tampered body, skew, malformed secret, negative skew.
        @test !Resend.verify_webhook(body, id, ts, sig, rotated_secret; now_unix)
        @test !Resend.verify_webhook(body, id, ts, chop(sig), secret; now_unix)
        @test !Resend.verify_webhook(body, id, ts, sig, secret; now_unix = typemax(UInt128))
        @test !Resend.verify_webhook(HTTP.Request("POST", "/"), secret; now_unix)
        @test Resend.verify_webhook(view(body, :), id, ts, "v1,invalid $sig", secret; now_unix)
        @test !Resend.verify_webhook(Vector{UInt8}(codeunits(body_str * " ")), id, ts, sig, secret; now_unix)
        @test !Resend.verify_webhook(body, id, string(now_unix - 301), sign_svix(secret, id, string(now_unix - 301), body), secret; now_unix)
        @test !Resend.verify_webhook(body, id, string(now_unix + 301), sign_svix(secret, id, string(now_unix + 301), body), secret; now_unix)
        @test !Resend.verify_webhook(body, id, ts, sig, chopprefix(secret, "whsec_"); now_unix)
        @test !Resend.verify_webhook(body, id, ts, sig, "whsec_!!!not-base64!!!"; now_unix)
        @test !Resend.verify_webhook(body, id, ts, sig, "whsec_"; now_unix)
        @test !Resend.verify_webhook(body, "", ts, sig, secret; now_unix)
        @test !Resend.verify_webhook(body, id, "not-a-number", sig, secret; now_unix)
        @test !Resend.verify_webhook(body, id, ts, sig, secret; now_unix, max_skew = -1)

        event = Resend.parse_webhook(body)
        @test String(copy(body)) == body_str
        @test event isa Resend.WebhookEvent
        @test event.type == "email.bounced"
        @test event.created_at == "2026-11-14T09:00:00Z"
        @test event.data !== nothing
        @test event.data.email_id == "em_123"
        @test event.data.to == ["player@example.com"]
        @test event.data.bounce !== nothing
        @test event.data.bounce.type == "Permanent"
        @test event.data.bounce.subType == "General"
        @test event.data.bounce.message == "Mailbox full"
        @test Resend.parse_webhook(body_str).data.email_id == "em_123"
    end

    # Lose the response after the server has received the complete POST.
    function send_to_a_dropping_server(; retries, idempotency_key)
        port, listener = Sockets.listenany(Sockets.localhost, 0)
        requests = Tuple{String,String}[]
        acceptor = @async while isopen(listener)
            sock = try
                Sockets.accept(listener)
            catch
                isopen(listener) && rethrow()
                break
            end
            try
                req = HTTP.read_request(sock)
                body = String(read(sock, req.content_length))
                push!(requests, (HTTP.header(req, "Idempotency-Key"), body))
            finally
                close(sock)
            end
        end
        err = try
            Resend.with_resend(KEY; base_url = "http://127.0.0.1:$port", retries) do
                caught(() -> Resend.send_email(hello(); idempotency_key))
            end
        finally
            close(listener)
            wait(acceptor)
        end
        @test err isa Exception && HTTP.isrecoverable(err)
        return requests
    end
    busy = """{"name":"rate_limit_exceeded","message":"Too many requests."}"""

    @testset "a send is not repeated unless asked, even with an idempotency key" begin
        with_stub(req -> (503, """{"name":"internal_server_error","message":"Try again."}""")) do seen
            err = caught(() -> Resend.send_email(hello(); idempotency_key = "k1"))
            @test err isa Resend.APIError && err.status == 503
            @test length(seen) == 1
        end
        @test length(send_to_a_dropping_server(; retries = 0, idempotency_key = "k2")) == 1
        @test_throws ArgumentError Resend.with_resend(() -> nothing, KEY; retries = -1)
    end

    @testset "retries waits as long as Resend asks and sends the same request again" begin
        arrivals = UInt64[]
        function first_refused(req)
            push!(arrivals, time_ns())
            return length(arrivals) == 1 ? (429, busy, "Retry-After" => "1") : accepted(req)
        end
        with_stub(first_refused; retries = 2) do seen
            response = Resend.send_email(hello(); idempotency_key = "k3")
            @test response.id == "email_1"
            @test length(seen) == 2 && seen[1] == seen[2]
            @test arrivals[2] - arrivals[1] >= 1_000_000_000
        end
        with_stub(req -> (503, "down"); retries = 2) do seen
            err = caught(() -> Resend.send_email_batch([hello()]; idempotency_key = "k4"))
            @test err isa Resend.APIError && err.status == 503
            @test length(seen) == 3 && allequal(seen)
            @test first(seen).headers["Idempotency-Key"] == "k4"
        end
        requests = send_to_a_dropping_server(; retries = 2, idempotency_key = "k5")
        @test length(requests) == 3 && allequal(requests)
        @test first(requests) == ("k5", JSON.json(hello(); omit_null = true))
    end

    @testset "retries never repeats a request that could deliver twice or can't succeed soon" begin
        # Without a key, Resend can't tell a repeated send from a new one.
        with_stub(req -> (429, busy, "Retry-After" => "1"); retries = 2) do seen
            @test caught(() -> Resend.send_email(hello())).status == 429
            @test length(seen) == 1
        end
        for key in (nothing, "   ")
            @test length(send_to_a_dropping_server(; retries = 2, idempotency_key = key)) == 1
        end
        # A quota refusal need not specify a reset time.
        quota = """{"name":"daily_quota_exceeded","message":"You have reached your daily email quota."}"""
        for reply in ((429, quota), (429, quota, "Retry-After" => "6"),
                      (503, "down", "Retry-After" => "Thu, 01 Jan 2099 00:00:00 GMT"),
                      (503, "down", "Retry-After" => "invalid"),
                      (500, "down", "Retry-After" => "1"))
            with_stub(req -> reply; retries = 1) do seen
                err = caught(() -> Resend.send_email(hello(); idempotency_key = "k6"))
                @test err isa Resend.APIError && err.status == first(reply)
                @test length(seen) == 1
            end
        end
        # A refusal of the email itself.
        with_stub(req -> (422, """{"name":"validation_error","message":"Bad"}"""); retries = 2) do seen
            @test caught(() -> Resend.send_email(hello(); idempotency_key = "k7")).status == 422
            @test length(seen) == 1
        end
    end

    @testset "a keep-alive connection the server closed while idle does not fail the next send" begin
        # The server drops idle connections after 1 s; the client reuses its pool after 2 s.
        with_stub(accepted; idle_timeout = 1) do seen
            @test Resend.send_email(hello()).id == "email_1"
            sleep(2)
            @test Resend.send_email(hello()).id == "email_1"
            @test length(seen) == 2
        end
    end

    @testset "sends need a client" begin
        @test_throws ErrorException Resend.send_email(hello())
        @test_throws ErrorException Resend.send_email_batch([hello()])
        @test Resend.with_resend(() -> 42, KEY) == 42
    end
end
