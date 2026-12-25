A batch report whose `exit_code` lies outside the 32-bit range is refused.
Before this change, reading such a report stopped the process.
