# stack-start-check CONTAINER UNIT LOG_LINE LIMIT
#
# Restarts CONTAINER when its current run has logged LOG_LINE and is not
# healthy: a start that failed without the process exiting, so Docker's
# restart policy does not see it (#239). Run every minute by
# `stack-<name>-start-check.timer` (modules/containers/compose-stack.nix).
#
# After LIMIT restarts with no healthy run between them it gives up: that run
# fails, which posts to Discord, and the later ones do nothing until the
# container is healthy again. The count is in $RUNTIME_DIRECTORY/restarts,
# so a reboot clears it too.
#
# The stack's lock is not taken: the unit's `up --wait` holds it for the whole
# start, which is when this is needed.
container=$1
unit=$2
log_line=$3
limit=$4
count_file=$RUNTIME_DIRECTORY/restarts

# No container, or Docker down: nothing to restart.
state=$(docker inspect -f '{{.State.Status}} {{.State.Health.Status}} {{.State.StartedAt}}' "$container" 2> /dev/null) || exit 0
read -r status health started <<< "$state"
[ "$status" = running ] || exit 0

# A damaged count is taken as none.
count=$(cat "$count_file" 2> /dev/null) || count=0
[[ $count =~ ^[0-9]+$ ]] || count=0

if [ "$health" = healthy ]; then
  [ "$count" -gt 0 ] || exit 0
  # `up --wait` can take the restart for a failure, and then the unit has
  # failed though the container is well. Starting it runs `up` again, which
  # changes nothing, and starts what follows the stack. Once only: if that
  # fails, the unit's own alert says so.
  case $(systemctl show -P ActiveState "$unit") in
    activating | reloading) exit 0 ;;
    failed)
      rm -f "$count_file"
      echo "$container is healthy after a restart; starting $unit, which had failed"
      systemctl start "$unit"
      ;;
    *)
      rm -f "$count_file"
      echo "$container is healthy after a restart"
      ;;
  esac
  exit 0
fi

# This run's log only. Not `grep -q`: it stops reading at the first match,
# and `docker logs` then fails the pipeline.
docker logs --since "$started" "$container" 2>&1 | grep -F -e "$log_line" > /dev/null || exit 0

if [ "$count" -gt "$limit" ]; then
  exit 0
fi
echo $((count + 1)) > "$count_file"
if [ "$count" -eq "$limit" ]; then
  echo "$container failed to start again after $limit restarts; leaving it alone" >&2
  exit 1
fi
echo "$container logged \"$log_line\" and is not healthy; restarting it ($((count + 1)) of $limit)"
# It is hung, so it gets 10 seconds to stop, not the stack's stop_grace_period.
docker restart --timeout 10 "$container"
