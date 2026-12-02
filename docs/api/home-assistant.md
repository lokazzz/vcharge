# Home Assistant integration (local HTTP API)

VibeCharge's opt-in HTTP API (PID §6.8, spec: [`openapi.yaml`](openapi.yaml)) lets Home Assistant read the battery
state and trigger actions on a Mac. All examples use placeholders: replace `studio-mac.local` with your Mac's
name and keep tokens in `secrets.yaml`.

## 1. Enable the API on the Mac

```sh
# LAN access needs TLS; the daemon uses a self-signed certificate.
sudo vcharge api enable --bind 0.0.0.0 --port 8737
vcharge api cert                                      # prints the SHA-256 fingerprint to pin
sudo vcharge api token create --name homeassistant --read-only   # for sensors
sudo vcharge api token create --name homeassistant-control        # only if HA should change things
```

Each token is printed **once**. Only a hash is stored; revoke it with `sudo vcharge api token revoke <name>`.
Requests reach the daemon as caller `token:<name>` from client address `http:<ip>`; `vcharge log` records both
for every change. Tokens cannot change `security.*` or `api.*` settings or manage tokens (403).

To test from another machine (`-k` skips CA validation; compare the fingerprint instead):

```sh
curl -sk -H "Authorization: Bearer $VCHARGE_TOKEN" https://studio-mac.local:8737/v1/state
# {"schema":1,"state":"sailing"}
```

Bound to `127.0.0.1` (the default), the API is plain HTTP and reachable only from the Mac itself.

## 2. `secrets.yaml`

Home Assistant can't splice a secret into a longer string, so store the whole header value:

```yaml
vcharge_read_auth: "Bearer vct_REPLACE_WITH_READ_ONLY_TOKEN"
vcharge_control_auth: "Bearer vct_REPLACE_WITH_CONTROL_TOKEN"
```

## 3. Sensors (`rest`)

One request to `/v1/status` feeds several sensors. Requests are rate-limited per token (default 10/s, burst 20),
so a `scan_interval` of 30–60 s is plenty.

```yaml
rest:
  - resource: https://studio-mac.local:8737/v1/status
    method: GET
    headers:
      Authorization: !secret vcharge_read_auth
    verify_ssl: false          # self-signed certificate; see the note on pinning below
    scan_interval: 60
    sensor:
      - name: "Studio Mac battery"
        unique_id: vcharge_studio_mac_battery
        value_template: "{{ value_json.battery.percent }}"
        unit_of_measurement: "%"
        device_class: battery
        state_class: measurement
      - name: "Studio Mac charge state"
        unique_id: vcharge_studio_mac_state
        value_template: "{{ value_json.state }}"
      - name: "Studio Mac charge limit"
        unique_id: vcharge_studio_mac_limit
        value_template: "{{ value_json.limit }}"
        unit_of_measurement: "%"
      - name: "Studio Mac battery temperature"
        unique_id: vcharge_studio_mac_temperature
        value_template: "{{ value_json.battery.temperatureC | default(none) }}"
        unit_of_measurement: "°C"
        device_class: temperature
        state_class: measurement
      - name: "Studio Mac battery health"
        unique_id: vcharge_studio_mac_health
        value_template: "{{ value_json.health.maxCapacityPct | default(none) }}"
        unit_of_measurement: "%"
    binary_sensor:
      - name: "Studio Mac adapter connected"
        unique_id: vcharge_studio_mac_adapter
        value_template: "{{ value_json.adapter.connected }}"
        device_class: plug
      - name: "Studio Mac charging"
        unique_id: vcharge_studio_mac_charging
        value_template: "{{ value_json.battery.charging }}"
        device_class: battery_charging
```

Optional fields (e.g. `temperatureC`) are omitted from the JSON when the hardware doesn't report them, hence
`default(none)`.

## 4. Actions (`rest_command`)

These need the control (non-read-only) token. Read-only tokens get `403`.

```yaml
rest_command:
  vcharge_set_limit:
    url: https://studio-mac.local:8737/v1/actions/limit
    method: POST
    headers:
      Authorization: !secret vcharge_control_auth
    content_type: "application/json"
    payload: '{"percent": {{ percent | int }}}'
    verify_ssl: false

  vcharge_topup:
    url: https://studio-mac.local:8737/v1/actions/topup
    method: POST
    headers:
      Authorization: !secret vcharge_control_auth
    verify_ssl: false

  vcharge_discharge:
    url: https://studio-mac.local:8737/v1/actions/discharge
    method: POST
    headers:
      Authorization: !secret vcharge_control_auth
    content_type: "application/json"
    payload: '{"to": {{ to | int }}}'
    verify_ssl: false

  vcharge_prevent_sleep:
    url: https://studio-mac.local:8737/v1/actions/sleep-prevent
    method: POST
    headers:
      Authorization: !secret vcharge_control_auth
    content_type: "application/json"
    payload: '{"seconds": {{ seconds | int }}}'
    verify_ssl: false

  vcharge_set_config:
    url: "https://studio-mac.local:8737/v1/config/{{ key }}"
    method: PUT
    headers:
      Authorization: !secret vcharge_control_auth
    content_type: "application/json"
    payload: '{"value": {{ value | tojson }}}'
    verify_ssl: false
```

Example automation: charge to 100% before a trip on the calendar.

```yaml
automation:
  - alias: "Top up the Studio Mac before travel"
    triggers:
      - trigger: calendar
        event: start
        entity_id: calendar.travel
        offset: "-03:00:00"
    actions:
      - action: rest_command.vcharge_topup
```

Other actions: `led` with `{"color": "auto|green|orange|orange-blink|off"}`, `pause`, `resume`, `calibrate`,
`sleep-allow` (see `openapi.yaml`). Example calls: `rest_command.vcharge_set_limit` with `data: {percent: 80}`,
`rest_command.vcharge_set_config` with `data: {key: "sailing.enabled", value: true}`.

## 5. Errors

Failures return the CLI exit code in a JSON body, mapped to an HTTP status:

```json
{"error":{"code":6,"name":"preconditionFailed","message":"…"}}
```

`400` usage · `401` missing/invalid token · `403` permission denied or read-only token · `409` precondition
failed · `423` locked (macOS calibration) · `429` rate limited · `501` unsupported on this Mac · `503` daemon
unavailable. With `security.require-sudo` on, the daemon refuses every change that doesn't come from root,
including changes over HTTP.

## 6. Live updates (optional)

`GET /v1/events` is a Server-Sent Events stream: `event: status` with the full snapshot on connect and on every
change, plus a `: keepalive` comment every 15 s. Home Assistant's `rest` integration polls instead. Use the
stream from dashboards or scripts:

```sh
curl -skN -H "Authorization: Bearer $VCHARGE_TOKEN" https://studio-mac.local:8737/v1/events
```

## Notes on TLS pinning

`verify_ssl: false` turns off certificate validation, which is fine on a trusted home LAN but doesn't stop
an attacker who can intercept traffic there. For stronger protection, add the certificate from
`vcharge api cert` to Home Assistant's trust store (or a reverse proxy that pins it) and set `verify_ssl: true`.
The certificate's subject alternative names include the host name it was created for, `localhost` and
`127.0.0.1`.
