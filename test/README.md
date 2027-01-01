# Phoenix telemetry tests

Run the private listener and related endpoint tests with
`mix test test/plug_test.exs test/ecto_test.exs test/http_test.exs --warnings-as-errors --max-cases 8 --seed 14801`.
Change the seed to vary test order.

Phoenix endpoint telemetry handlers receive events from the whole VM. PlugTest
runs in ExUnit's synchronous phase so its private listener checks cannot see
the synthetic endpoint events from the async EctoTest. EctoTest still tests
overlapping requests in separate tasks. Keep new async endpoint emitters and
subscribers isolated from each other. ExUnit scheduling only isolates cases
within one run, so supervise test processes and stop their services before
the next case starts.

The listener test checks the total duration count across all labels after
each request while the registry is running. The 503 probe checks the socket
response after the registry has stopped. ExUnit stops supervised instances
before the handler baseline check runs, including after a failed assertion.

To roll back, revert the test change. That restores async scheduling for
PlugTest and reintroduces the possibility of cross-test observations.
