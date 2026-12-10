#!/usr/bin/env bash
# firmware/uart_rx.c (the computer's keyboard and mouse over the UART)
# against a model of the UART's 16-byte receiver: uart_rx/test.c.
set -euo pipefail
cd "$(dirname "$0")"
out=$(mktemp -d)
gcc -O1 -g -Wall -Wextra -fsanitize=address,undefined -DUART_RX_TEST -I../firmware \
    uart_rx/test.c ../firmware/uart_rx.c -o "$out/test"
"$out/test"
rm "$out/test"; rmdir "$out"
