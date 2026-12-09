# INC-NNN: <title in plain words>

Copy to `INC-NNN.md` when a page arrives (the next free number), commit the
first version as soon as it is opened. The acknowledgement time is the one
IRM records when the page is acknowledged in the app (MTTA, hypothesis H6). Blameless: systems and decisions, not
people. Same format as `docs/gameday/postmortem-template.md` (Google SRE book,
chapter 15), with the soak's measures.

| | |
|---|---|
| Alert(s) | e.g. SoakSLOFastBurn slo=latency |
| Paged at (UTC) | IRM alert group, first notification |
| Acknowledged at (UTC) | IRM alert group, acknowledged |
| Mitigated at (UTC) | when the burn stopped (dashboard, driver log) |
| Resolved at (UTC) | alert resolved |
| In on-call hours (08-23 CET) | yes / no |
| Injection | the postmortem fills this after the fact: C<n> from the calendar, or "none: a real fault" |
| Status | open / postmortem written / action items closed |

## Summary

Two or three sentences: what users saw, for how long, how it ended.

## Impact

- Requests: … sent, … errors, … slow (driver log, `run.sh status`)
- Availability budget spent in the incident: … % of the 14 days' budget
- Latency budget spent in the incident: … %

## Timeline (UTC)

| Time | Event | Source |
|---|---|---|

## How it was found, and what helped

## Root cause

## What went well / what did not

## Action items

| Action | Owner | Due | Status |
|---|---|---|---|
