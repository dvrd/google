// A stand-in for the live probe, for the controller's command-line check
// (tasks qualify:cli). The controller passes only PATH, LANG, LC_ALL, TZ and
// TMPDIR, so the program takes its behaviour from its own file name:
//
//   stall  writes its pid to <scope>.pid and sleeps, to be interrupted
//   other  prints a successful probe result; cells are Owned after a write
package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:time"

RESULT_HEAD :: `{"schema":1,"ok":true,"reason":"None","provider_kind":"None","provider_status":200,"write_effect":"Response_Received","cells":"`
RESULT_TAIL :: `","requests":6,"token_exchanges":2,"trust_kind":"None"}`

main :: proc() {
	scope, action := "", ""

	for index := 1; index + 1 < len(os.args); index += 1 {
		switch os.args[index] {
		case "--scope":
			scope = os.args[index + 1]
		case "--action":
			action = os.args[index + 1]
		}
	}

	if filepath.base(os.args[0]) == "stall" {
		pid := fmt.aprintf("%d\n", os.get_pid())

		if scope == "" || os.write_entire_file(fmt.aprintf("%s.pid", scope), transmute([]u8)pid) != nil {
			os.exit(1)
		}

		time.sleep(20 * time.Second)
		os.exit(0)
	}

	fmt.print(RESULT_HEAD, "Owned" if action == "write" else "Empty", RESULT_TAIL, "\n", sep = "")
}
