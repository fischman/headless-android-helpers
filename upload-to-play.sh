#!/usr/bin/env bash
#
# AMI: NOTE: this has never been used. Had Claude write it thinking
# maybe I'd use it instead of manually clicking around Play Console,
# but haven't reviewed or tried it yet.
#
# Upload a signed AAB to a Play Console testing track via the Google Play Developer API.
#
# One-time setup:
#   1. Google Cloud Console -> IAM & Admin -> Service Accounts -> Create service account
#      -> Keys -> Add key -> JSON. Save it as ~/keystores/play-service-account.json (chmod 600).
#   2. In the same Cloud project: APIs & Services -> Library -> enable "Google Play Android Developer API".
#   3. Play Console -> Users and permissions -> Invite new users -> enter the service account's
#      email -> App permissions: add this app with at least "Release to testing tracks"
#      (and "View app information") -> Invite. Permissions can take a few minutes to propagate.
#   The first release of an app must be created manually in the Console; the API only works after that.
#
# Usage:
#   ./upload-to-play.sh [--track alpha|internal|beta|production|NAME] [--draft] [--notes "text"] [--yes]
#                       [--changes-not-sent-for-review] [--project DIR] [--module NAME] [path.aab]
#     --track    Track to release to. Default: alpha (= "Closed testing" in the Console).
#     --draft    Create the release as a draft instead of rolling it out. An app that has never been
#                published only accepts draft releases.
#     --notes    en-US release notes for this release.
#     --yes      Don't ask before a full rollout to the production track.
#     --changes-not-sent-for-review
#                Commit with changesNotSentForReview=true, for when the API's commit error asks for it.
#     --project, --module  As for build-and-deploy.sh: which project's (app module's) AAB to upload.
#     path.aab   Default: the app module's build/outputs/bundle/release/*.aab (output of
#                build-and-deploy.sh --release-aab --build-only).
#   The package to release comes from the AAB.
#
# Env:
#   PLAY_SERVICE_ACCOUNT_JSON  Path to the service account key. Default: ~/keystores/play-service-account.json
#
# Requires: curl, openssl, python3, java, bundletool (all from install-android-sdk.sh).

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SA_JSON="${PLAY_SERVICE_ACCOUNT_JSON:-$HOME/keystores/play-service-account.json}"

TRACK="alpha"
STATUS="completed"
NOTES=""
AAB=""
PROJECT=""
WANT_MODULE=""
YES=false
COMMIT_QUERY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --track|--notes|--project|--module) [ $# -ge 2 ] || die "$1 needs a value" ;;&
    --track) TRACK="$2"; shift 2 ;;
    --draft) STATUS="draft"; shift ;;
    --notes) NOTES="$2"; shift 2 ;;
    --yes) YES=true; shift ;;
    --changes-not-sent-for-review) COMMIT_QUERY="?changesNotSentForReview=true"; shift ;;
    --project) PROJECT="$2"; shift 2 ;;
    --module) WANT_MODULE="$2"; shift 2 ;;
    -h|--help) sed -n '/^# Upload a signed AAB/,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) die "Unknown argument: $1" ;;
    *) [ -z "$AAB" ] || die "More than one AAB given: $AAB, $1"; AAB="$1"; shift ;;
  esac
done
[ -n "$TRACK" ] || die "--track needs a value"

if [ -z "$AAB" ]; then
  set-root "$PROJECT"
  set-module "$WANT_MODULE"
  AAB="$(ls -t "$MODDIR"/build/outputs/bundle/release/*.aab 2>/dev/null | head -1 || true)"
fi
[ -f "$AAB" ] || die "AAB not found${AAB:+: $AAB} (build it with build-and-deploy.sh --release-aab --build-only)"
[ -f "$SA_JSON" ] || die "Service account key not found: $SA_JSON"

PACKAGE="$(package-of "$AAB")"
API="https://androidpublisher.googleapis.com/androidpublisher/v3/applications/$PACKAGE"
UPLOAD_API="https://androidpublisher.googleapis.com/upload/androidpublisher/v3/applications/$PACKAGE"
# Track names go into a URL path; custom closed-testing tracks can have any name.
TRACK_URL="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$TRACK")"
echo "==> Releasing $PACKAGE from $AAB"

if [ "$TRACK" = production ] && [ "$STATUS" = completed ] && ! $YES; then
  [ -t 0 ] || die "Not rolling out to 100% of production without --yes (or use --draft)"
  read -r -p "Roll out $PACKAGE to 100% of production? Type 'yes': " REPLY
  [ "$REPLY" = yes ] || die "Aborted"
fi

umask 077
TMP="$(mktemp -d)"
EDIT_ID=""
CURL=(curl -sS --globoff --connect-timeout 30)
# Deletes the edit if it is still open (an error, or Ctrl-C), so nothing half-done is left on the server.
function cleanup() {
  if [ -n "$EDIT_ID" ]; then
    "${CURL[@]}" --max-time 60 -o /dev/null -X DELETE -H "@$TMP/auth.hdr" "$API/edits/$EDIT_ID" || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# --- OAuth2: service-account JWT -> access token ----------------------------------------------
# json-get <file> <key> [what the file is, for the error message]
function json-get() {
  python3 -c '
import json, sys
try:
    print(json.load(open(sys.argv[1]))[sys.argv[2]])
except Exception as e:
    sys.exit("ERROR: no %s in %s (%s: %s)" % (sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else sys.argv[1], type(e).__name__, e))
' "$@"
}
function b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

SA_EMAIL="$(json-get "$SA_JSON" client_email)"
json-get "$SA_JSON" private_key > "$TMP/key.pem"

NOW="$(date +%s)"
HEADER="$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)"
CLAIMS="$(printf '{"iss":"%s","scope":"https://www.googleapis.com/auth/androidpublisher","aud":"https://oauth2.googleapis.com/token","iat":%d,"exp":%d}' \
  "$SA_EMAIL" "$NOW" "$((NOW + 3600))" | b64url)"
SIG="$(printf '%s.%s' "$HEADER" "$CLAIMS" | openssl dgst -sha256 -sign "$TMP/key.pem" | b64url)"
rm -f "$TMP/key.pem"
# The assertion and the token go to curl in files, to keep them off its command line.
printf '%s.%s.%s' "$HEADER" "$CLAIMS" "$SIG" > "$TMP/jwt"

echo "==> Authenticating as $SA_EMAIL..."
"${CURL[@]}" -o "$TMP/token.json" -w '%{http_code}' https://oauth2.googleapis.com/token \
  --data-urlencode 'grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer' \
  --data-urlencode "assertion@$TMP/jwt" > "$TMP/status"
[ "$(cat "$TMP/status")" = 200 ] || { echo "ERROR: token request failed:" >&2; cat "$TMP/token.json" >&2; exit 1; }
printf 'Authorization: Bearer %s' "$(json-get "$TMP/token.json" access_token "the token response")" > "$TMP/auth.hdr"

# --- Play Developer API helpers --------------------------------------------------------------
# api <METHOD> <URL> [extra curl args...] ; response body is left in $TMP/resp.json
function api() {
  local method="$1" url="$2"; shift 2
  local status
  status="$("${CURL[@]}" -o "$TMP/resp.json" -w '%{http_code}' -X "$method" \
    -H "@$TMP/auth.hdr" "$url" "$@")" || die "$method $url: curl failed"
  if [ "${status:0:1}" != 2 ]; then
    echo "ERROR: $method $url -> HTTP $status" >&2
    cat "$TMP/resp.json" >&2; echo >&2
    exit 1
  fi
}

echo "==> Opening edit..."
api POST "$API/edits" -H 'Content-Type: application/json' -d '{}'
EDIT_ID="$(json-get "$TMP/resp.json" id "the edits.insert response")"

echo "==> Uploading $AAB ($(du -h "$AAB" | cut -f1))..."
# -T streams the file; --data-binary would read all of it into memory first.
api POST "$UPLOAD_API/edits/$EDIT_ID/bundles?uploadType=media" \
  -H 'Content-Type: application/octet-stream' -T "$AAB"
VERSION_CODE="$(json-get "$TMP/resp.json" versionCode "the bundles.upload response")"
echo "    versionCode $VERSION_CODE"

echo "==> Assigning versionCode $VERSION_CODE to track '$TRACK' (status: $STATUS)..."
python3 - "$TRACK" "$VERSION_CODE" "$STATUS" "$NOTES" > "$TMP/track.json" <<'PY'
import json, sys
track, vc, status, notes = sys.argv[1:5]
release = {"versionCodes": [vc], "status": status}
if notes:
    release["releaseNotes"] = [{"language": "en-US", "text": notes}]
print(json.dumps({"track": track, "releases": [release]}))
PY
api PUT "$API/edits/$EDIT_ID/tracks/$TRACK_URL" -H 'Content-Type: application/json' --data-binary "@$TMP/track.json"

echo "==> Committing edit..."
# A POST without a body needs an explicit Content-Length, or Google answers 411 over HTTP/1.1.
api POST "$API/edits/$EDIT_ID:commit$COMMIT_QUERY" -H 'Content-Length: 0'
EDIT_ID=""

echo "==> Done. versionCode $VERSION_CODE is now $STATUS on the '$TRACK' track."
echo "    https://play.google.com/console/"
