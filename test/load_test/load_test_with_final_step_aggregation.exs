# Example Typhoon load test.
#
# Run it with:
#
#     mix typhoon.run test/load_test/example_load_test.exs
#
# It is self-contained (no real server needed): the "requests" below just sleep
# briefly and return canned values so you can see the full lifecycle — hooks,
# sessions, step output threading, delays and replay — without any setup.

defmodule ExampleLoadTest do
  use Typhoon
  import ExUnit.Assertions

  # 5 virtual users, each replaying the scenario 3 times, injected over 1 second.
  # (iterations and test_duration are mutually exclusive; swap in test_duration
  # to run for a fixed wall-clock window instead.)
  typhoon_config do
    [
      users: 5,
      iterations: 3,
      final_step_aggregation: {true, :test_table},
      ramp_up_duration: Duration.new!(second: 1)
    ]
  end

  scenario "Checkout flow",
    before_scenario: &setup/1,
    after_scenario: &teardown/1 do
    step("Open session", &open_session/1, 1)
    |> step("Add to cart", &add_to_cart/2, 1)
    |> delay(Duration.new!(microsecond: {50_000, 6}))
    |> step("Checkout", &checkout/2, 1)
  end

  # Runs once; its return value seeds every user's session.
  def setup(session) do
    Map.put(session, :endpoint, "https://shop.example.com")
  end

  # Runs once after the whole run completes; receives the seed session.
  def teardown(session) do
    IO.puts("Load test against #{session.endpoint} complete.")
    final_results = :ets.lookup(:test_table, :final_results)
    assert final_results != nil
    # same as users * iterations.
    assert Enum.count(final_results) == 15
    session
  end

  # 1-arity step: ignores previous output. Emits a session id as its output.
  def open_session(session) do
    Process.sleep(10)
    session_id = "sess-#{System.unique_integer([:positive])}"
    {Map.put(session, :session_id, session_id), session_id}
  end

  # 2-arity step: receives the previous step's output (the session id).
  def add_to_cart(session, session_id) do
    Process.sleep(10)
    cart = %{session_id: session_id, items: ["sku-1", "sku-2"]}
    {Map.put(session, :cart, cart), cart}
  end

  # 2-arity step: receives the cart from the previous step.
  def checkout(session, cart) do
    Process.sleep(10)
    order_id = "order-#{System.unique_integer([:positive])}"
    IO.puts("  checked out #{length(cart.items)} items -> #{order_id}")
    {Map.put(session, :order_id, order_id), order_id}
  end

  typhoon_run do
    ["Checkout flow"]
  end
end
