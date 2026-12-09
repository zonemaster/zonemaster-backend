# Test Lifecycle Database Model

Each test in the `test_results` table is always in exactly one lifecycle state,
stored in the `state` column. These are the possible states and associated
invariants:

| State       | Meaning                                                                            | Progress | Timestamps                                |
|-------------|------------------------------------------------------------------------------------|----------|-------------------------------------------|
| `waiting`   | The test has been created and is waiting for a worker.                             | `0`      | `started_at` and `ended_at` are unset.    |
| `running`   | The test has been claimed by a worker for processing.                              | `1`-`99` | `started_at` is set; `ended_at` is unset. |
| `completed` | The test finished normally.                                                        | `100`    | `started_at` and `ended_at` are set.      |
| `cancelled` | The test was terminated because it exceeded the configured maximum execution time. | `100`    | `started_at` and `ended_at` are set.      |
| `crashed`   | The worker processing the test died before the test finished.                      | `100`    | `started_at` and `ended_at` are set.      |

A `CHECK` constraint enforces that the `state` column has one of the above
values.

The `state` column is the authoritative source of a test's lifecycle state. The
`progress` column represents processing progress. The relationship between these
columns shown in the table reflects the current implementation and is subject to
change. Consumers must not infer the value of either column from the value of
the other.

## State Transitions

The only valid transitions are:

```text
waiting -> running  |-> completed
                    |-> cancelled
                    |-> crashed
```

All other state changes are invalid. A test can enter `cancelled` when the
backend's maximum execution time is exceeded. A test can enter `crashed` when
the test worker dies. These terminal states include the corresponding backend
result entries:

- `cancelled`: `BACKEND_TEST_AGENT:UNABLE_TO_FINISH_TEST`
- `crashed`: `BACKEND_TEST_AGENT:TEST_DIED`
