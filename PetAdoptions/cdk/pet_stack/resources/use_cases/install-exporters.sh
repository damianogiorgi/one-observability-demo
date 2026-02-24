#!/bin/bash
set -e

# --- Configuration ---
NODE_EXPORTER_VERSION="1.8.2"
APACHE_EXPORTER_VERSION="0.13.4"
COLLECTD_EXPORTER_VERSION="0.6.0"
STATSD_EXPORTER_VERSION="0.26.0"

INSTALL_DIR="/opt/exporters"
BIN_DIR="/usr/local/bin"

# Detect Architecture
ARCH=$(uname -m)
case $ARCH in
    x86_64)  PROM_ARCH="amd64" ;;
    aarch64) PROM_ARCH="arm64" ;;
    *)       echo "Unsupported architecture: $ARCH"; exit 1 ;;
esac
yum instlall -y git
echo "Detected architecture: $ARCH (Prometheus arch: $PROM_ARCH)"

# Create directories
sudo mkdir -p "$INSTALL_DIR"
sudo mkdir -p "$INSTALL_DIR/bin"

# --- Helper: Install Systemd Service ---
install_service() {
    local name=$1
    local exec_command=$2
    local description=$3
    local working_dir=${4:-""}
    local after=${5:-"network.target"}
    local stdout_log=${6:-""}

    echo "Creating systemd service for $name..."
    
    # Build the service file
    {
        echo "[Unit]"
        echo "Description=$description"
        echo "After=$after"
        echo ""
        echo "[Service]"
        echo "Type=simple"
        echo "User=root"
        [ -n "$working_dir" ] && echo "WorkingDirectory=$working_dir"
        echo "ExecStart=$exec_command"
        echo "Restart=always"
        [ -n "$stdout_log" ] && echo "StandardOutput=append:$stdout_log"
        [ -n "$stdout_log" ] && echo "StandardError=append:$stdout_log"
        echo ""
        echo "[Install]"
        echo "WantedBy=multi-user.target"
    } | sudo tee "/etc/systemd/system/${name}.service" > /dev/null

    sudo systemctl daemon-reload
    sudo systemctl enable "$name"
    sudo systemctl restart "$name"
    echo "$name is now running."
}

# --- 1. Node Exporter ---
echo "Installing Node Exporter..."
URL="https://github.com/prometheus/node_exporter/releases/download/v${NODE_EXPORTER_VERSION}/node_exporter-${NODE_EXPORTER_VERSION}.linux-${PROM_ARCH}.tar.gz"
curl -sL "$URL" | tar -xz -C "$INSTALL_DIR"
sudo ln -sf "$INSTALL_DIR/node_exporter-${NODE_EXPORTER_VERSION}.linux-${PROM_ARCH}/node_exporter" "$BIN_DIR/node_exporter"
install_service "node_exporter" "$BIN_DIR/node_exporter" "Prometheus Node Exporter"

# --- 2. Apache Exporter ---
echo "Installing Apache and Apache Exporter..."
# Install Apache if not present
if ! command -v httpd &> /dev/null; then
    sudo yum install -y httpd
fi

# Configure mod_status
cat <<EOF | sudo tee /etc/httpd/conf.d/status.conf > /dev/null
<Location "/server-status">
    SetHandler server-status
    Require local
</Location>
ExtendedStatus On
EOF
sudo systemctl restart httpd

# Install Exporter
URL="https://github.com/Lusitaniae/apache_exporter/releases/download/v${APACHE_EXPORTER_VERSION}/apache_exporter-${APACHE_EXPORTER_VERSION}.linux-${PROM_ARCH}.tar.gz"
curl -sL "$URL" | tar -xz -C "$INSTALL_DIR"
sudo ln -sf "$INSTALL_DIR/apache_exporter-${APACHE_EXPORTER_VERSION}.linux-${PROM_ARCH}/apache_exporter" "$BIN_DIR/apache_exporter"
install_service "apache_exporter" "$BIN_DIR/apache_exporter --scrape_uri=http://localhost/server-status?auto" "Prometheus Apache Exporter"

# --- 3. CollectD Exporter ---
echo "Installing CollectD and CollectD Exporter..."
# Install CollectD (handling Amazon Linux 2 extras)
if command -v amazon-linux-extras &> /dev/null; then
    sudo amazon-linux-extras install collectd -y
fi
sudo yum install -y collectd || echo "Collectd not found in standard repos, skipping collectd daemon install"

# Configure CollectD to send to exporter if installed
if [ -f /etc/collectd.conf ]; then
    # Ensure network plugin is loaded and configured
    if ! grep -q "LoadPlugin network" /etc/collectd.conf; then
        echo 'LoadPlugin network' | sudo tee -a /etc/collectd.conf > /dev/null
    fi
    cat <<EOF | sudo tee -a /etc/collectd.conf > /dev/null

<Plugin network>
    Server "127.0.0.1" "25826"
</Plugin>
EOF
    sudo systemctl restart collectd || true
fi

# Install Exporter
URL="https://github.com/prometheus/collectd_exporter/releases/download/v${COLLECTD_EXPORTER_VERSION}/collectd_exporter-${COLLECTD_EXPORTER_VERSION}.linux-${PROM_ARCH}.tar.gz"
curl -sL "$URL" | tar -xz -C "$INSTALL_DIR"
sudo ln -sf "$INSTALL_DIR/collectd_exporter-${COLLECTD_EXPORTER_VERSION}.linux-${PROM_ARCH}/collectd_exporter" "$BIN_DIR/collectd_exporter"
install_service "collectd_exporter" "$BIN_DIR/collectd_exporter" "Prometheus CollectD Exporter"

# --- 4. StatsD Exporter ---
echo "Installing StatsD Exporter..."
URL="https://github.com/prometheus/statsd_exporter/releases/download/v${STATSD_EXPORTER_VERSION}/statsd_exporter-${STATSD_EXPORTER_VERSION}.linux-${PROM_ARCH}.tar.gz"
curl -sL "$URL" | tar -xz -C "$INSTALL_DIR"
sudo ln -sf "$INSTALL_DIR/statsd_exporter-${STATSD_EXPORTER_VERSION}.linux-${PROM_ARCH}/statsd_exporter" "$BIN_DIR/statsd_exporter"
install_service "statsd_exporter" "$BIN_DIR/statsd_exporter" "Prometheus StatsD Exporter"

# --- 5. Node.js & StatsD Daemon Setup ---
echo "Installing Node.js..."
# Install Node.js from NodeSource repository
sudo yum install -y https://rpm.nodesource.com/pub_16.x/nodistro/repo/nodesource-release-nodistro-1.noarch.rpm
sudo yum install -y nodejs --setopt=nodesource-nodejs.module_hotfixes=1

echo "Installing StatsD daemon..."
STATSD_DIR="/opt/statsd"
sudo mkdir -p "$STATSD_DIR"
cd "$STATSD_DIR"
sudo git clone https://github.com/statsd/statsd .
sudo npm ci

# Create StatsD configuration
echo "Configuring StatsD..."
cat <<'EOF' | sudo tee "$STATSD_DIR/config.js" > /dev/null
{
  backends: [ "./backends/console" ]
}
EOF

# Install StatsD service using helper
install_service "statsd" "/usr/bin/node stats.js $STATSD_DIR/config.js" "StatsD Metrics Daemon" "$STATSD_DIR" "network.target" "$STATSD_DIR/statsd.log"

# Create StatsD exporter mapping configuration
echo "Configuring StatsD exporter mappings..."
cat <<'EOF' | sudo tee "/opt/statsd/mapping-config.yaml" > /dev/null
mappings:
  - match: "api.*.*.*"
    name: "api_metrics"
    labels:
      path: "$1"
      method: "$2"
      status: "$3"
EOF

# --- 6. Sample Node.js Application ---
echo "Setting up sample Node.js application..."
APP_DIR="/opt/app"
sudo mkdir -p "$APP_DIR"
cd "$APP_DIR"

# Initialize Node.js project
sudo bash -c "echo '{\"name\": \"statsd-sample\", \"version\": \"1.0.0\"}' > package.json"
sudo npm install express node-statsd --save

# Create the sample application
echo "Creating sample Node.js application..."
cat <<'EOF' | sudo tee "$APP_DIR/index.js" > /dev/null
const express = require('express')
const StatsD = require('node-statsd')

const statsdClient = new StatsD({
  host: "localhost",
  port: 9125
})

const app = express()
const port = 4000

let incrVar

app.get('/hello', (req, res) => {
  incrVar = `${req.path}.${req.method}.200`
  incrVar = `api.${incrVar.substring(1)}`
  statsdClient.increment(incrVar)

  res.status(200).send('Hello World!')
})

app.use('/', (req, res) => {
  incrVar = `${req.path}.${req.method}.404`
  incrVar = `api.${incrVar.substring(1)}`
  statsdClient.increment(incrVar)

  res.status(404).send('Not found.')
})

app.listen(port, () => {
  console.log(`Example app listening on port ${port}`)
})
EOF

# Install sample app service using helper
install_service "app" "/usr/bin/node index.js" "Sample Node.js Application with StatsD" "$APP_DIR" "network.target statsd.service" "$APP_DIR/app.log"

# --- 7. Hey Load Testing Tool ---
echo "Installing Hey load testing tool..."
HEY_URL="https://storage.googleapis.com/hey-releases/hey_linux_amd64"
sudo curl -sL "$HEY_URL" -o "$BIN_DIR/hey"
sudo chmod +x "$BIN_DIR/hey"
echo "Hey installed at $BIN_DIR/hey"

echo "=================================================="
echo "All exporters and StatsD configured successfully!"
echo "=================================================="
echo "Exporters:"
echo "  Node Exporter:      http://localhost:9100/metrics"
echo "  Apache Exporter:    http://localhost:9117/metrics"
echo "  CollectD Exporter:  http://localhost:9103/metrics"
echo "  StatsD Exporter:    http://localhost:9102/metrics"
echo "=================================================="
echo "Services:"
echo "  StatsD daemon:              $STATSD_DIR"
echo "  Sample Node.js app:         $APP_DIR"
echo "  StatsD mapping config:      $STATSD_DIR/mapping-config.yaml"
echo "=================================================="
echo "To test the sample app:"
echo "  curl http://localhost:4000/hello"
echo "  curl http://localhost:4000/bye"
echo "=================================================="
