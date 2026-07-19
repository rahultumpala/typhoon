# typhoon
A Load testing framework in Elixir

### Features

1. Basic Feature set
	1. Virtual users
	2. Ramp up duration
	3. Ramp down duration
	4. Test Duration
2. Dataset execution
	1. Fixed dataset 
	2. Circular dataset
3. Scenario based testing
	1. Hooks
		1. Before scenario
		2. After scenario
	2. Steps
		1. Supports executing custom code in the scenario and provide logical isolation
	3. Replay
		1. Replay prev step in scenario N times
		2. Replay prev K steps in scenario N times
		3. Replay whole scenario
			1. N times
			2. Or for a fixed duration
4. Metrics
	1. Emit Telemetry events
	2. Export Prometheus metrics
