#!/usr/bin/env bash
# Dikte servisinin bu sunucudaki gerçek hızını ölçer (konteynerin içinde, ~20 sn'lik Türkçe rapor sesiyle).
cd "$(dirname "$0")" || exit 1
docker compose --profile dikte exec -T dikte python bench.py
