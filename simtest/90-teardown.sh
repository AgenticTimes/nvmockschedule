#!/usr/bin/env bash
set -euo pipefail
kind delete cluster --name nv72-sim || true
