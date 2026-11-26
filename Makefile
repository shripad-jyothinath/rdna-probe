CXX ?= g++
CXXFLAGS = -O3 -std=c++17 -Wall -Wextra -Iinclude -pthread

BIN_DIR = bin
RESULTS_DIR = results
SRC_DIR = src

TARGETS = $(BIN_DIR)/pointer_chase $(BIN_DIR)/eviction_engine

.PHONY: all clean run plot hip

all: $(TARGETS)

$(BIN_DIR):
	mkdir -p $(BIN_DIR)

$(RESULTS_DIR):
	mkdir -p $(RESULTS_DIR)

$(BIN_DIR)/pointer_chase: $(SRC_DIR)/pointer_chase.cpp include/timer.hpp | $(BIN_DIR)
	$(CXX) $(CXXFLAGS) $< -o $@

$(BIN_DIR)/eviction_engine: $(SRC_DIR)/eviction_engine.cpp include/timer.hpp | $(BIN_DIR)
	$(CXX) $(CXXFLAGS) $< -o $@

run: all | $(RESULTS_DIR)
	@echo "=== Running Memory Hierarchy Pointer Chaser ==="
	./$(BIN_DIR)/pointer_chase $(RESULTS_DIR)/host_pointer_chase.csv
	@echo ""
	@echo "=== Running Infinity Cache Eviction Benchmark ==="
	./$(BIN_DIR)/eviction_engine $(RESULTS_DIR)/eviction_results.csv

plot:
	python3 scripts/plot_latency_profile.py

hip:
	@if command -v hipcc >/dev/null 2>&1; then \
		echo "Building AMD HIP kernel with hipcc..."; \
		hipcc -O3 -std=c++17 -Wall hip/probe_amd.hip -o $(BIN_DIR)/probe_amd; \
	else \
		echo "Note: hipcc not found in PATH. Build on AMD ROCm host using hip/build_hip.sh"; \
	fi

clean:
	rm -rf $(BIN_DIR)
