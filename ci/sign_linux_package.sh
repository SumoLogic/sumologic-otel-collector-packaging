#!/usr/bin/env bash
# Signs an RPM or DEB package with a GPG key held in DigiCert Software Trust
# Manager. The private key never leaves DigiCert: gpg reaches it through
# DigiCert's smart-card daemon (ssm-scd).
#
# Usage: ./sign_linux_package.sh PACKAGE_FILE
#
# Required environment:
#   SM_HOST, SM_API_KEY, SM_CLIENT_CERT_FILE, SM_CLIENT_CERT_PASSWORD
#       DigiCert credentials (same ones used for Windows signing)
#   SM_GPG_KEYPAIR_ID    ID of the GPG keypair in Software Trust Manager
#   SM_GPG_FINGERPRINT   fingerprint of the signing (sub)key

set -euo pipefail

package="${1:?usage: $0 PACKAGE_FILE}"

# On failure, show what the smart-card daemon logged, since gpg only reports
# "General error".
dump_scd_log() {
  echo "--- ssm-scd log (last 80 lines)" >&2
  tail -n 80 "${HOME}/.signingmanager/logs/ssm-scd.log" >&2 \
    || echo "no ssm-scd log found" >&2
}
trap dump_scd_log ERR

export SM_LOG_LEVEL=TRACE

for var in SM_HOST SM_API_KEY SM_CLIENT_CERT_FILE SM_CLIENT_CERT_PASSWORD \
  SM_GPG_KEYPAIR_ID SM_GPG_FINGERPRINT; do
  if [ -z "${!var:-}" ]; then
    echo "Required environment variable was not found: ${var}" >&2
    exit 1
  fi
done

if [ ! -f "${package}" ]; then
  echo "Package not found: ${package}" >&2
  exit 1
fi

# The package is built in a Docker container running as root, so it and its
# directory are not writable by the runner user. rpmsign and debsigs rewrite
# the file through a temporary file in the same directory.
sudo chown "$(id -u):$(id -g)" "${package}" "$(dirname "${package}")"

tools_dir="$(mktemp -d)"
download_url="https://one.digicert.com/signingmanager/api-ui/v1/releases"

echo "Installing signing tools"
sudo apt-get update -qq
sudo apt-get install -y -qq gnupg rpm debsigs

curl -fsS -H "x-api-key: ${SM_API_KEY}" \
  -o "${tools_dir}/smtools-linux-x64.tar.gz" \
  "${download_url}/smtools-linux-x64.tar.gz/download"
curl -fsS -H "x-api-key: ${SM_API_KEY}" \
  -o "${tools_dir}/ssm-scd" \
  "${download_url}/ssm-scd-linux-x64/download"
tar -xzf "${tools_dir}/smtools-linux-x64.tar.gz" -C "${tools_dir}"
chmod 755 "${tools_dir}/ssm-scd" "${tools_dir}/smtools-linux-x64/smctl"

# Point gpg-agent at DigiCert's smart-card daemon.
mkdir -p "${HOME}/.gnupg"
chmod 700 "${HOME}/.gnupg"
echo "scdaemon-program ${tools_dir}/ssm-scd" > "${HOME}/.gnupg/gpg-agent.conf"

# On systemd hosts gpg-agent is started by a user socket unit, which does not
# inherit this shell's environment. Without the SM_* variables ssm-scd falls
# back to the default host and has no credentials (401 "Invalid JWT/S token").
systemctl --user import-environment \
  SM_HOST SM_API_KEY SM_CLIENT_CERT_FILE SM_CLIENT_CERT_PASSWORD SM_LOG_LEVEL \
  || echo "systemctl --user import-environment failed, continuing" >&2
gpgconf --kill all

# Fetch the public key and key stubs for the keypair, and make sure gpg can
# reach the key through the daemon.
"${tools_dir}/smtools-linux-x64/smctl" gpg keyring download "${SM_GPG_KEYPAIR_ID}"
gpg --list-keys "${SM_GPG_FINGERPRINT}"
gpg --card-status > /dev/null \
  || echo "gpg --card-status failed, checking for key stubs anyway" >&2
# This is what signing needs: gpg must know the key lives on the daemon.
gpg --list-secret-keys "${SM_GPG_FINGERPRINT}" > /dev/null

case "${package}" in
  *.rpm)
    # rpm defaults to gpg2, which does not exist on Ubuntu runners.
    rpmsign --define "__gpg $(command -v gpg)" \
      --define "_gpg_name ${SM_GPG_FINGERPRINT}" --addsign "${package}"

    # Verify against a throwaway rpm database so the runner is left untouched.
    rpm_db="$(mktemp -d)"
    gpg --armor --export "${SM_GPG_FINGERPRINT}" > "${tools_dir}/public.asc"
    rpm --dbpath "${rpm_db}" --import "${tools_dir}/public.asc"
    # rpm -K exits 0 for an unsigned package, so require the signature result.
    if ! grep -q "signatures OK" <<< "$(rpm --dbpath "${rpm_db}" -K "${package}")"; then
      echo "RPM signature verification failed for ${package}" >&2
      exit 1
    fi
    ;;
  *.deb)
    debsigs --sign=origin -k "${SM_GPG_FINGERPRINT}" "${package}"

    # debsigs adds the signature as an ar member named _gpgorigin.
    if ! grep -qx "_gpgorigin" <<< "$(ar t "${package}")"; then
      echo "Signature member not found in ${package}" >&2
      exit 1
    fi
    ;;
  *)
    echo "Unsupported package type: ${package}" >&2
    exit 1
    ;;
esac

gpgconf --kill all
echo "Signed ${package}"
