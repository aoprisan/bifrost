# examples/quotes over REST (`just quotes`): septar's paths and answers.

GET {{base}}/api/v1/tickers
HTTP 200
[Asserts]
jsonpath "$" count == 3
jsonpath "$[0]" == "AAPL"

GET {{base}}/api/v1/quotes
HTTP 200
[Asserts]
jsonpath "$" count == 3
jsonpath "$[0].symbol" == "AAPL"
jsonpath "$[0].stale" isBoolean

GET {{base}}/api/v1/quotes/spy
HTTP 200
[Asserts]
jsonpath "$.symbol" == "SPY"

GET {{base}}/api/v1/quotes/MSFT
HTTP 404
[Asserts]
header "Content-Type" contains "json"
jsonpath "$.error" == "unknown symbol: MSFT"

GET {{base}}/api/v1/nowhere
HTTP 404
[Asserts]
jsonpath "$.error" isString

GET {{base}}/health
HTTP 200
[Asserts]
jsonpath "$.status" == "ok"
jsonpath "$.tickers" == 3

# Reads keep no trace (ServeOptions.trace = .writes).
GET {{base}}/api/v1/tickers
HTTP 200
[Captures]
trace: header "X-Trace-Id"

GET {{base}}/_agent/trace/{{trace}}
HTTP 404
[Asserts]
jsonpath "$.error.code" == "trace_not_kept"

# The stream's commands are not ops a caller can run.
POST {{base}}/op/stream.subscribe
Idempotency-Key: k1
{"symbols":["AAPL"]}
HTTP 404
[Asserts]
jsonpath "$.error.code" == "unknown_op"
jsonpath "$.error.next[*].op" not contains "stream.subscribe"
jsonpath "$.error.next[*].op" not contains "stream.connect"
