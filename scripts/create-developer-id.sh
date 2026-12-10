#!/bin/bash
# One-time setup: creates a "Developer ID Application" certificate on the Apple developer account
# via the App Store Connect API and installs it (with its private key) in the login Keychain.
# The private key is generated locally and never leaves this Mac.
set -euo pipefail
cd "$(dirname "$0")/.."
if security find-identity -v -p codesigning | grep -q "Developer ID Application"; then
  echo "A Developer ID Application identity is already in the keychain:"
  security find-identity -v -p codesigning | grep "Developer ID Application"
  exit 0
fi
W="$(mktemp -d)"; chmod 700 "$W"
trap 'rm -rf "$W"' EXIT
/usr/bin/openssl req -new -newkey rsa:2048 -nodes -keyout "$W/key.pem" -out "$W/req.csr" \
  -subj "/emailAddress=${CERT_EMAIL:?Set CERT_EMAIL to the Apple developer account email}/CN=Developer ID/C=US" 2>/dev/null
/usr/bin/python3 - "$W" <<'PY'
import json, sys
w = sys.argv[1]
csr = open(f"{w}/req.csr").read()
json.dump({"data": {"type": "certificates", "attributes": {"certificateType": "DEVELOPER_ID_APPLICATION_G2", "csrContent": csr}}},
          open(f"{w}/body.json", "w"))
PY
swift scripts/asc.swift POST /v1/certificates "$W/body.json" > "$W/resp.json"
if [ "$(head -1 "$W/resp.json")" != "201" ]; then
  echo "Apple refused the request:"; sed 1d "$W/resp.json" | /usr/bin/python3 -c "import json,sys; print([e.get('detail') for e in json.load(sys.stdin).get('errors', [])])"
  exit 1
fi
sed 1d "$W/resp.json" | /usr/bin/python3 -c "import json,sys,base64; open(sys.argv[1],'wb').write(base64.b64decode(json.load(sys.stdin)['data']['attributes']['certificateContent']))" "$W/cert.cer"
/usr/bin/openssl x509 -inform DER -in "$W/cert.cer" -out "$W/cert.pem"
P12PASS="$(/usr/bin/openssl rand -hex 16)"
/usr/bin/openssl pkcs12 -export -inkey "$W/key.pem" -in "$W/cert.pem" -out "$W/id.p12" -passout "pass:$P12PASS"
security import "$W/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P "$P12PASS" -T /usr/bin/codesign -T /usr/bin/productsign >/dev/null
echo "Installed:"
security find-identity -v -p codesigning | grep "Developer ID Application"
