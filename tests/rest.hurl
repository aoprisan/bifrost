# REST bindings (docs/rest-bindings.md) on the example app, beside the agent contract.
# Run by `just rest` (and `just conformance`): hurl --test --variable base=... --variable run_id=...

# A customer: 201, the output itself, a trace one header away.
POST {{base}}/customers
Idempotency-Key: rest-cus-{{run_id}}
{"name": "Rest SRL", "currency": "EUR", "vat_code": "RO{{run_id}}"}
HTTP 201
[Asserts]
header "Content-Type" == "application/json"
header "X-Trace-Id" matches "^tr_"
header "Link" contains "rel=\"trace\""
jsonpath "$.customer_id" matches "^cus_"
jsonpath "$.ok" not exists
[Captures]
cus: jsonpath "$.customer_id"

# The same key replays the same answer.
POST {{base}}/customers
Idempotency-Key: rest-cus-{{run_id}}
{"name": "Rest SRL", "currency": "EUR", "vat_code": "RO{{run_id}}"}
HTTP 201
[Asserts]
header "Idempotent-Replayed" == "true"
jsonpath "$.customer_id" == "{{cus}}"

# A domain error mapped to 409, as problem+json.
POST {{base}}/customers
Idempotency-Key: rest-cus-dup-{{run_id}}
{"name": "Other SRL", "currency": "EUR", "vat_code": "RO{{run_id}}"}
HTTP 409
[Asserts]
header "Content-Type" == "application/problem+json"
jsonpath "$.status" == 409
jsonpath "$.code" == "duplicate_vat_code"
jsonpath "$.type" == "urn:op:customer.create:duplicate_vat_code"
jsonpath "$.next[0].op" == "customer.search"

# A write without an Idempotency-Key: 428.
POST {{base}}/invoices
{"customer_id": "{{cus}}", "lines": [{"description": "x", "amount_cents": 1}]}
HTTP 428
[Asserts]
jsonpath "$.code" == "idempotency_key_required"

# Two invoices: 201 with Location.
POST {{base}}/invoices
Idempotency-Key: rest-inv-1-{{run_id}}
{"customer_id": "{{cus}}", "lines": [{"description": "Audit", "amount_cents": 9900}]}
HTTP 201
[Asserts]
header "Location" matches "^/invoices/inv_"
jsonpath "$.total_cents" == 9900
[Captures]
inv1: jsonpath "$.invoice_id"
loc1: header "Location"

POST {{base}}/invoices
Idempotency-Key: rest-inv-2-{{run_id}}
{"customer_id": "{{cus}}", "lines": [{"description": "Fees", "amount_cents": 100}]}
HTTP 201
[Captures]
inv2: jsonpath "$.invoice_id"
trace_create: header "X-Trace-Id"

# Read it back at its Location.
GET {{base}}{{loc1}}
HTTP 200
[Asserts]
jsonpath "$.invoice_id" == "{{inv1}}"
jsonpath "$.status" == "draft"
jsonpath "$.lines[0].description.untrusted" == "Audit"
[Captures]
trace_get: header "X-Trace-Id"

# The trace says which route the call came in on.
GET {{base}}/_agent/trace/{{trace_get}}
HTTP 200
[Asserts]
jsonpath "$.op" == "invoice.get"
jsonpath "$.http.method" == "GET"
jsonpath "$.http.path" == "/invoices/{{inv1}}"

GET {{base}}/invoices/inv_missing
HTTP 404
[Asserts]
header "Content-Type" == "application/problem+json"
jsonpath "$.code" == "invoice_not_found"
jsonpath "$.path" == "/invoice_id"

# A list: the output object, its cursor in the body and in Link rel="next".
GET {{base}}/invoices?customer_id={{cus}}&limit=1
HTTP 200
[Asserts]
jsonpath "$.items" count == 1
jsonpath "$.next_cursor" isString
header "Link" contains "rel=\"next\""
[Captures]
cursor: jsonpath "$.next_cursor"
first: jsonpath "$.items[0].invoice_id"

GET {{base}}/invoices?customer_id={{cus}}&limit=1&cursor={{cursor}}
HTTP 200
[Asserts]
jsonpath "$.items" count == 1
jsonpath "$.items[0].invoice_id" != "{{first}}"

# Query values convert by the input's types; bad ones are 400 with the member's pointer.
GET {{base}}/invoices?limit=many
HTTP 400
[Asserts]
jsonpath "$.code" == "invalid_input"
jsonpath "$.path" == "/limit"

GET {{base}}/invoices?limit=0
HTTP 400
[Asserts]
jsonpath "$.path" == "/limit"

GET {{base}}/invoices?colour=red
HTTP 400
[Asserts]
jsonpath "$.path" == "/colour"

# A member in both the path and the body, with different values.
POST {{base}}/invoices/{{inv1}}/issue
Idempotency-Key: rest-issue-clash-{{run_id}}
{"invoice_id": "inv_other"}
HTTP 400
[Asserts]
jsonpath "$.path" == "/invoice_id"

# A plan: nothing applied; its commit goes to /op/{name}/commit.
POST {{base}}/invoices?mode=plan
Idempotency-Key: rest-inv-plan-{{run_id}}
{"customer_id": "{{cus}}", "lines": [{"description": "Plan", "amount_cents": 5}]}
HTTP 200
[Asserts]
jsonpath "$.commit_token" matches "^ct_"
jsonpath "$.commit" == "/op/invoice.create/commit"
jsonpath "$.effects[0].kind" == "insert"
jsonpath "$.data.total_cents" == 5

# Issue (irreversible; the suite's server auto-approves it), then again: 409.
POST {{base}}/invoices/{{inv1}}/issue
Idempotency-Key: rest-issue-{{run_id}}
HTTP 200
[Asserts]
jsonpath "$.status" == "issued"

POST {{base}}/invoices/{{inv1}}/issue
Idempotency-Key: rest-issue-again-{{run_id}}
HTTP 409
[Asserts]
jsonpath "$.code" == "already_issued"

# Delete always waits for a human: 202 with the approval in Location.
DELETE {{base}}/invoices/{{inv2}}
Idempotency-Key: rest-del-{{run_id}}
HTTP 202
[Asserts]
header "Location" matches "^/_agent/approvals/ap_"
jsonpath "$.code" == "approval_required"

# A bound path with another method: 405 and Allow.
PUT {{base}}/invoices/{{inv1}}
HTTP 405
[Asserts]
header "Allow" contains "GET"
header "Allow" contains "DELETE"

# The routes are in OpenAPI; descriptors stay as the contract defines them.
GET {{base}}/openapi.json
HTTP 200
[Asserts]
jsonpath "$.paths['/invoices/{invoice_id}'].get.operationId" == "invoice_get_http"
jsonpath "$.paths['/invoices/{invoice_id}'].get.responses['404']" exists
jsonpath "$.paths['/invoices'].post.responses['201']" exists
jsonpath "$.paths['/op/invoice.get']" exists

GET {{base}}/_agent/ops/invoice.get
HTTP 200
[Asserts]
jsonpath "$.http" not exists
jsonpath "$.route" not exists
