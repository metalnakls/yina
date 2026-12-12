#!/bin/bash

# Shared timing helpers for release scripts using the maintainer's Moscow rule.
is_allowed_even_git_minute() {
  local hour_text minute_text hour minute
  read -r hour_text minute_text <<<"$(TZ=Europe/Moscow date -r "${1:-$(date '+%s')}" '+%H %M')"
  hour=$((10#$hour_text))
  minute=$((10#$minute_text))
  (( minute % 2 == 0 && minute != 30 && minute != 50 && (minute != 0 || hour % 2 == 0 || hour == 1) ))
}

wait_for_even_git_minute() {
  while ! is_allowed_even_git_minute; do sleep 1; done
}

next_even_git_timestamp() {
  local epoch
  epoch=$(( (${1:-$(date '+%s')} / 60 + 1) * 60 ))
  until is_allowed_even_git_minute "$epoch"; do epoch=$((epoch + 60)); done
  TZ=Europe/Moscow date -r "$epoch" '+%s %z'
}
