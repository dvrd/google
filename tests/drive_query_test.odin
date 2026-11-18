package tests

import google "shared:google"
import "core:testing"

@(test)
drive_operation_query_retains_literal_braces_and_escaped_markers :: proc(t: ^testing.T) {
	cases := []struct {
		key, expected: string,
	} {
		{"op-123", "trashed = false and appProperties has { key='botOperation' and value='op-123' }"},
		{
			"invoice's\\marker",
			"trashed = false and appProperties has { key='botOperation' and " + "value='invoice\\'s\\\\marker' }",
		},
		{
			"braces{percent%}",
			"trashed = false and appProperties has { key='botOperation' and " + "value='braces{percent%}' }",
		},
	}

	for item in cases {
		query := google.drive_operation_query(item.key)
		defer delete(query)
		testing.expect_value(t, query, item.expected)
	}
}
