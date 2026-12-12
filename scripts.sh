#!/bin/bash
# Norsa Script Menu - Auto-detects scripts in scripts/ folder

# The scripts live beside this menu, so it works in any checkout.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$SCRIPT_DIR/scripts"

# Collect script names (excluding this menu script itself)
SCRIPTS=()
for f in "$SCRIPTS_DIR"/*.sh; do
    [ ! -f "$f" ] && continue
    basename_f=$(basename "$f")
    if [ "$basename_f" = "scripts.sh" ]; then
        continue
    fi
    SCRIPTS+=("$basename_f")
done

# Sort script names alphabetically
if [ "${#SCRIPTS[@]}" -gt 0 ]; then
    IFS=$'\n' SORTED=($(sort <<<"${SCRIPTS[*]}")); unset IFS
fi

# Display menu
echo "Available scripts:"
echo "=================="
TOTAL=${#SORTED[@]}
for i in "${!SORTED[@]}"; do
    echo "$((i + 1)). ${SORTED[$i]}"
done
echo "0. Exit"

# Get user choice
read -p "Enter choice [0-$TOTAL]: " CHOICE

# Exit if user chooses 0
if [ "$CHOICE" = "0" ]; then
    echo "Goodbye!"
    exit 0
fi

# Validate choice is a number and within range
if ! [[ "$CHOICE" =~ ^[0-9]+$ ]]; then
    echo "Invalid choice! Please enter a number."
    exit 1
fi

if [ "$CHOICE" -ge 1 ] && [ "$CHOICE" -le "$TOTAL" ]; then
    INDEX=$((CHOICE - 1))
    SELECTED="${SORTED[$INDEX]}"
    echo "Running: $SELECTED"
    bash "$SCRIPTS_DIR/$SELECTED"
else
    echo "Invalid choice! Valid choices are 0-$TOTAL"
fi
