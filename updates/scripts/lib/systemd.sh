#!/usr/bin/env bash
# systemd.sh — Install and manage clustereye-api systemd service

readonly SERVICE_NAME="clustereye-api"
readonly SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"

systemd::install() {
  log::step "Installing systemd service"

  local template="${CE_SCRIPT_DIR}/templates/clustereye-api.service"
  local unit_content
  unit_content=$(cat "$template")

  # The local PostgreSQL's service has another name on RHEL; none if external
  if [[ "${CE_POSTGRES}" == "external" ]]; then
    unit_content=$(echo "$unit_content" | sed 's/ postgresql\.service//')
  else
    unit_content=$(echo "$unit_content" | sed "s/ postgresql\.service/ ${CE_PG_SERVICE:-postgresql}.service/")
  fi

  # Strip influxdb.service from After= if not local
  if [[ "${CE_INFLUXDB}" != "local" ]]; then
    unit_content=$(echo "$unit_content" | sed 's/ influxdb\.service//')
  fi

  echo "$unit_content" > "$SERVICE_FILE"
  chmod 0644 "$SERVICE_FILE"
  chown root:root "$SERVICE_FILE"

  systemctl daemon-reload
  systemctl enable "$SERVICE_NAME"
  # verify::wait decides whether it works.
  systemctl stop "$SERVICE_NAME" 2>/dev/null || true
  if verify::start_api; then log::ok "Service $SERVICE_NAME installed"; fi
}
