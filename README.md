# fluent-plugin-dynatrace-radiant

A production-hardened Fluentd output plugin for the [Dynatrace Generic Log Ingest API v2](https://docs.dynatrace.com/docs/dynatrace-api/environment-api/log-monitoring-v2/post-ingest-logs).

Modernized fork of [fluent-plugin-dynatrace](https://github.com/dynatrace-oss/fluent-plugin-dynatrace) by Dynatrace OSS (Apache 2.0).

## Improvements over upstream

- Multi-worker support (`multi_workers_ready? = true`)
- Configurable HTTP timeouts (`open_timeout`, `read_timeout`)
- TLS certificate options (`ca_file`, `client_cert`, `client_key`)
- Batch limits by record count (`batch_size`, default 5000) and serialized bytes
  (`max_request_bytes`, default 4 MiB)
- One persistent HTTP connection per flush thread
- Connection recovery on IOError
- Ruby >= 3.0.0 (optimized for 3.3+)
- Fluentd >= 1.0

## Configuration

The plugin registers under both `dynatrace_radiant` and the vendor-neutral
`dynatrace`, so either name works as `@type` (since 0.1.1).

```
<match dynatrace.**>
  @type dynatrace_radiant

  active_gate_url https://your-active-gate.example.com/api/v2/logs/ingest
  api_token YOUR_API_TOKEN

  # TLS (optional)
  ssl_verify_none false
  ca_file /path/to/ca.pem

  # Timeouts
  open_timeout 10
  read_timeout 30

  # Batching
  batch_size 5000
  max_request_bytes 4m

  # Preserve the event time, including logs buffered during an outage
  inject_timestamp true

  <buffer>
    flush_interval 5s
    chunk_limit_size 5m
    flush_at_shutdown true
    total_limit_size 64m
    overflow_action drop_oldest_chunk
  </buffer>
</match>
```

## Requests, timestamps and buffering (since 0.1.2)

| Parameter | Default | Behaviour |
| --- | --- | --- |
| `batch_size` | `5000` | Maximum number of records per request. |
| `max_request_bytes` | `4m` (4 MiB) | Maximum UTF-8 JSON request size, including array brackets, commas and the trailing newline. Must be positive. A single oversized record is sent alone with a warning containing only its request size and `log_type`, when present. |
| `inject_timestamp` | `true` | Add `@timestamp` as an Integer containing the Fluentd event time in epoch milliseconds. Set `false` to disable injection; an existing timestamp field is preserved. |

Each request is one JSON array. Records are prepared and serialized once, and
either limit can start a new request. Byte accounting includes generated content
and UTF-8 sanitizing. The 4 MiB default leaves room below the 5 MB limit of some
older/Classic and generic ingest paths. Logs ingest API v2 allows requests up to
10 MB and 50,000 records; a batch exceeding 16 MB after processing gets 413.
Increasing these settings requires considering both record count and byte size.

With timestamp injection enabled, logs held during an outage keep their event
time. Without an outgoing timestamp, Dynatrace assigns the ingest time.

Without a `<buffer>` section, Fluentd uses a memory buffer with these plugin
defaults, separately for each output instance:

| Buffer setting | Default |
| --- | --- |
| `flush_at_shutdown` | `true` |
| `chunk_limit_size` | `5m` (5 MiB) |
| `flush_interval` | `5s` |
| `total_limit_size` | `64m` (64 MiB) |
| `overflow_action` | `drop_oldest_chunk` |

At capacity, the oldest queued chunk is discarded to make room for new logs.
This bounds buffered data at the cost of losing older logs during a prolonged
outage. The limit covers buffered data, not all process memory; serialization
and HTTP requests need additional memory. Multiple outputs each have their own
buffer. Memory buffers do not survive a process restart. Explicit `<buffer>`
settings override these defaults, including `@type file`, `total_limit_size`
and `overflow_action block`.

Client certificates support both RSA and EC private keys through `client_key`.
Connections are created lazily per flush thread and closed after the flush
threads stop during shutdown.

## Responses and delivery

| Response or failure | Behaviour |
| --- | --- |
| `204` and other `2xx`, except `200` | Success. |
| `200` | Partial success. Warn with the status and the first 512 characters of the response body, then continue. |
| `400`, `413` | Permanent rejection. Log an error with status, record count and the first 512 characters of the response body; drop that batch and continue with later batches in the chunk. |
| `401`, `403`, `404`, `429`, other `4xx` | Raise so Fluentd retries the chunk. |
| All `5xx` and other non-`2xx` statuses outside the drop cases | Raise so Fluentd retries the chunk. |
| Network errors and timeouts | Raise so Fluentd retries the chunk. |

The API token is redacted from response excerpts and propagated error messages.
Retryable status errors include only the status, without the response body.

Delivery is **at-least-once** for retried chunks: if a later batch in a chunk
fails with a retryable error, Fluentd retries the whole chunk, so earlier batches
can be sent twice. This is not a guarantee against loss: permanent rejections,
records rejected in a partial success, buffer overflow, and memory-buffer loss
on restart can discard logs.

## Missing messages and levels (since 0.1.2)

With the defaults, records without a message field get readable `content` made
from their fields in order, as `key=value` pairs. Empty strings and nil values
are skipped. Values containing spaces or special characters are quoted and
escaped. Original fields stay in the record. Existing message and level fields
are recognized without regard to key case and are preserved.

For example, this access-log record:

```json
{"LOGID":42,"OPNAME":"SEARCH","BINDDN":"cn=Jane Doe,dc=example","FILTER":"(uid=jdoe)","RESULTCODE":0,"ERRORMESSAGE":""}
```

gets these additional fields:

```json
{"loglevel":"INFO","content":"LOGID=42 OPNAME=SEARCH BINDDN=\"cn=Jane Doe,dc=example\" FILTER=\"(uid=jdoe)\" RESULTCODE=0"}
```

A missing level is read from an uppercase level immediately after the timestamp
and optional thread token at the start of a text message. If that does not match,
the plugin uses the LDAP result code: 0, 5, 6, 10 and 14 mean `INFO`; 1, 51, 52,
53, 54 and 80 mean `ERROR`; other integers mean `WARN`. `WARNING` in text becomes
`WARN`. No match leaves the level absent.

| Parameter | Default | Behaviour |
| --- | --- | --- |
| `content_fallback` | `logfmt` | Generate missing content as `logfmt` or `json`; `none` disables generation. |
| `content_fallback_exclude_keys` | `[]` | Array of exact field names to leave out of generated content. `@timestamp` is always left out. Original fields are retained. |
| `level_from_message` | `true` | Read a missing level from the first 256 bytes of a timestamped message. |
| `ldap_result_code_key` | `RESULTCODE` | Field to use for LDAP level mapping. An empty string disables it. |

All outgoing string keys and values, including nested fields, are converted to
valid UTF-8. Valid UTF-8 bytes in binary strings are preserved; invalid bytes
become `�` so they do not prevent JSON encoding.

## Installation

```bash
gem install fluent-plugin-dynatrace-radiant
```

## License

Apache License 2.0
