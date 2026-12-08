#!/bin/bash
# Boot script for every store server (used by Launch Template fawh-lt).
# Installs the unchanged Flask store, reads secrets from Parameter Store at boot,
# and runs it under systemd on port 8000. No secret is stored in this file.
dnf install -y git python3.11 python3.11-pip
useradd -r -m -d /opt/store store || true
git clone -q https://github.com/AymanMahmoud33/dar-al-oud-store.git /opt/store/app
cd /opt/store/app
python3.11 -m venv .venv && .venv/bin/pip install -q -r requirements.txt
curl -s -o rds-ca.pem https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem
export AWS_DEFAULT_REGION=us-east-1
P() { aws ssm get-parameter --name "/fawh/$1" --with-decryption --query Parameter.Value --output text; }
cat > /opt/store/store.env <<ENV
DB_HOST=$(P db/host)
DB_NAME=store
DB_USER=store_app
DB_PASSWORD=$(P db/app_password)
DB_SSL_CA=/opt/store/app/rds-ca.pem
SECRET_KEY=$(P app/secret_key)
ADMIN_PASSWORD=$(P app/admin_password)
IMAGE_BASE_URL=/images
ENV
chmod 600 /opt/store/store.env
chown -R store:store /opt/store
cat > /etc/systemd/system/store.service <<SVC
[Unit]
Description=Dar Al-Oud store
After=network-online.target
[Service]
User=store
WorkingDirectory=/opt/store/app
EnvironmentFile=/opt/store/store.env
ExecStart=/opt/store/app/.venv/bin/gunicorn -w 2 -b 0.0.0.0:8000 --access-logfile - app:app
Restart=always
[Install]
WantedBy=multi-user.target
SVC
systemctl daemon-reload && systemctl enable --now store
