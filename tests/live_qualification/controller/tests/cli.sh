#!/bin/bash
set -euo pipefail
umask 077
controller=${1:?Pass the compiled qualification controller}
work=$(mktemp -d /tmp/google-native-cli.XXXXXX)
child=
trap '[[ -z $child ]] || { kill "$child" 2>/dev/null || :; wait "$child" 2>/dev/null || :; }; rm -rf "$work"' EXIT
printf '%s' fake-private-material > "$work/credential"
cat > "$work/fake" <<'FAKE'
#!/bin/sh
set -eu
action=
while [ "$#" -gt 0 ]; do
 if [ "$1" = --action ]; then action=$2; fi
 shift
done
cells=Empty
[ "$action" != write ] || cells=Owned
printf '{"schema":1,"ok":true,"reason":"None","provider_kind":"None","provider_status":200,"write_effect":"Response_Received","cells":"%s","requests":6,"token_exchanges":2,"trust_kind":"None"}\n' "$cells"
FAKE
chmod 700 "$work/fake"
jq -n --arg credential "$work/credential" '{schema:1,credential_file:$credential,spreadsheet_id:"fixture_spreadsheet",drive_folder_id:"fixture_folder",allow_write:true}' > "$work/scope.json"
"$controller" plan --scope "$work/scope.json" --binary "$work/fake" --state-dir "$work/state" > "$work/plan.json"
jq -e '.phase=="PREPARED" and .qualified==false' "$work/plan.json" > /dev/null
"$controller" run --scope "$work/scope.json" --state-dir "$work/state" --live > "$work/complete.json"
jq -e '.phase=="COMPLETE" and .qualified==true and .write_result.cells=="Owned" and .cleanup_result.cells=="Empty"' "$work/complete.json" > /dev/null
"$controller" status --state-dir "$work/state" > "$work/status.json"
jq -s -e '.[0]==.[1]' "$work/complete.json" "$work/status.json" > /dev/null
cat > "$work/stall" <<'STALL'
#!/bin/sh
set -eu
scope=
while [ "$#" -gt 0 ]; do
 if [ "$1" = --scope ]; then scope=$2; fi
 shift
done
printf '%s\n' "$$" > "${scope}.pid"
sleep 20
STALL
chmod 700 "$work/stall"
"$controller" plan --scope "$work/scope.json" --binary "$work/stall" --state-dir "$work/stalled" > /dev/null
"$controller" run --scope "$work/scope.json" --state-dir "$work/stalled" --live > "$work/interrupted.json" & child=$!
for ((i=0;i<100;i++)); do [[ ! -f $work/scope.json.pid ]] || break; sleep .02; done
[[ -f $work/scope.json.pid ]]
peer=$(cat "$work/scope.json.pid")
kill -TERM "$child"
code=0
wait "$child" || code=$?
child=
[[ $code == 2 ]]
jq -e '.phase=="READ_INTENT" and .reason=="NATIVE_OUTCOME_UNKNOWN" and .qualified==false' "$work/interrupted.json" > /dev/null
if kill -0 "$peer" 2>/dev/null; then printf 'Owned child survived\n' >&2; exit 1; fi
printf '%s\n' 'Google CLI plan/run/status and interrupted-child cleanup: PASS'
