#!/usr/bin/env bash
# One-time signing setup for the TestFlight workflow, runnable on Windows in
# Git Bash — no Mac needed. Everything secret stays in ~/gemocode-signing
# (outside the repo) and goes straight to GitHub repo secrets via `gh`.
#
#   Step 1:  bash scripts/ios-signing-setup.sh csr
#            -> creates the private key and dist.csr to upload to Apple.
#
#   Step 2:  put these four downloads into ~/gemocode-signing :
#              distribution.cer                (Apple Distribution certificate)
#              Gemocode_AppStore.mobileprovision
#              GemocodeWidgets_AppStore.mobileprovision
#              AuthKey_XXXXXXXXXX.p8           (App Store Connect API key)
#            then:
#            bash scripts/ios-signing-setup.sh secrets <TEAM_ID> <ASC_KEY_ID> <ASC_ISSUER_ID>
set -euo pipefail

DIR="$HOME/gemocode-signing"
REPO="Ogureq/MediTrack"
mkdir -p "$DIR"

case "${1:-}" in
  csr)
    if [ -f "$DIR/dist.key" ]; then
      echo "A key already exists at $DIR/dist.key — keeping it."
    else
      openssl genrsa -out "$DIR/dist.key" 2048
    fi
    # MSYS_NO_PATHCONV keeps Git Bash from mangling the "/CN=..." subject,
    # but it also stops path conversion, so hand openssl Windows-style
    # paths there (cygpath exists only in Git Bash / MSYS).
    KEY_PATH="$DIR/dist.key"
    CSR_PATH="$DIR/dist.csr"
    if command -v cygpath >/dev/null 2>&1; then
      KEY_PATH="$(cygpath -m "$KEY_PATH")"
      CSR_PATH="$(cygpath -m "$CSR_PATH")"
    fi
    MSYS_NO_PATHCONV=1 openssl req -new -key "$KEY_PATH" -out "$CSR_PATH" \
      -subj "/CN=Gemocode Distribution"
    echo
    echo "Done. Upload this file to Apple when creating the certificate:"
    echo "  $DIR/dist.csr"
    ;;

  secrets)
    TEAM_ID="${2:?usage: secrets <TEAM_ID> <ASC_KEY_ID> <ASC_ISSUER_ID>}"
    ASC_KEY_ID="${3:?missing ASC_KEY_ID}"
    ASC_ISSUER_ID="${4:?missing ASC_ISSUER_ID}"
    P8="$DIR/AuthKey_${ASC_KEY_ID}.p8"
    for f in dist.key distribution.cer Gemocode_AppStore.mobileprovision GemocodeWidgets_AppStore.mobileprovision; do
      [ -f "$DIR/$f" ] || { echo "Missing $DIR/$f"; exit 1; }
    done
    [ -f "$P8" ] || { echo "Missing $P8"; exit 1; }

    P12_PASSWORD="$(openssl rand -hex 16)"
    openssl x509 -inform DER -in "$DIR/distribution.cer" -out "$DIR/dist.pem"
    # Legacy ciphers: the macOS `security import` tool rejects OpenSSL 3's
    # default PKCS#12 encryption.
    openssl pkcs12 -export -inkey "$DIR/dist.key" -in "$DIR/dist.pem" -out "$DIR/dist.p12" \
      -passout "pass:$P12_PASSWORD" \
      -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1

    gh secret set APPLE_TEAM_ID          --repo "$REPO" --body "$TEAM_ID"
    gh secret set ASC_KEY_ID             --repo "$REPO" --body "$ASC_KEY_ID"
    gh secret set ASC_ISSUER_ID          --repo "$REPO" --body "$ASC_ISSUER_ID"
    gh secret set DIST_CERT_P12_PASSWORD --repo "$REPO" --body "$P12_PASSWORD"
    base64 -w0 "$DIR/dist.p12"                                 | gh secret set DIST_CERT_P12_BASE64  --repo "$REPO"
    base64 -w0 "$DIR/Gemocode_AppStore.mobileprovision"        | gh secret set APP_PROFILE_BASE64    --repo "$REPO"
    base64 -w0 "$DIR/GemocodeWidgets_AppStore.mobileprovision" | gh secret set WIDGET_PROFILE_BASE64 --repo "$REPO"
    gh secret set ASC_KEY_P8 --repo "$REPO" < "$P8"
    echo
    echo "All 8 secrets are set. Start a build: GitHub -> Actions -> TestFlight -> Run workflow."
    ;;

  *)
    sed -n '2,17p' "$0"
    exit 1
    ;;
esac
