#!/bin/sh -l

set -ex

if [ -n "$INPUT_PATH" ]; then
  # Allow user to change directories in which to run Fly commands.
  cd "$INPUT_PATH" || exit
fi

PR_NUMBER=$(jq -r .number /github/workflow/event.json)
if [ -z "$PR_NUMBER" ]; then
  echo "This action only supports pull_request actions."
  exit 1
fi

GITHUB_REPOSITORY_NAME=${GITHUB_REPOSITORY#"$GITHUB_REPOSITORY_OWNER"/}
EVENT_TYPE=$(jq -r .action /github/workflow/event.json)

# Default the Fly app name to pr-{number}-{repo_owner}-{repo_name}
app="${INPUT_NAME:-pr-$PR_NUMBER-$GITHUB_REPOSITORY_OWNER-$GITHUB_REPOSITORY_NAME}"
# Change underscores to hyphens.
app=$(echo "$app" | sed 's/_/-/g')
region="${INPUT_REGION:-${FLY_REGION:-iad}}"
org="${INPUT_ORG:-${FLY_ORG:-personal}}"
config="${INPUT_CONFIG:-fly.toml}"
image_arg=""
build_args=""
build_secrets=""
env_vars=""

if ! echo "$app" | grep "$PR_NUMBER"; then
  echo "For safety, this action requires the app's name to contain the PR number."
  exit 1
fi

# PR was closed - remove the Fly app if one exists and exit.
if [ "$EVENT_TYPE" = "closed" ]; then
  flyctl apps destroy "$app" -y || true
  exit 0
fi

if [ -n "$INPUT_BUILD_ARGS" ]; then
  for ARG in $(echo "$INPUT_BUILD_ARGS" | tr " " "\n"); do
    build_args="$build_args --build-arg ${ARG}"
  done
fi

if [ -n "$INPUT_BUILD_SECRETS" ]; then
  for ARG in $(echo "$INPUT_BUILD_SECRETS" | tr " " "\n"); do
    build_secrets="$build_secrets --build-secret ${ARG}"
  done
fi

if [ -n "$INPUT_IMAGE" ]; then
  image_arg="--image $INPUT_IMAGE"
fi

# Deploy the Fly app, creating it first if needed.
if ! flyctl status --app "$app"; then
  # Backup the original config file since 'flyctl launch' messes up the [build.args] section
  cp "$config" "$config.bak"

  # shellcheck disable=SC2086 # we want word splitting
  set -f &&
    IFS=' ' flyctl launch --name "$app" --config "$config" --copy-config \
      --no-deploy \
      --region "$region" \
      --org "$org" \
      ${image_arg} \
      ${build_args} \
      ${build_secrets} \
      $INPUT_LAUNCH_OPTIONS
  set +f

  # Restore the original config file
  cp "$config.bak" "$config"
fi

if [ -n "$INPUT_SECRETS" ]; then
  echo "$INPUT_SECRETS" | tr " " "\n" | flyctl secrets import --app "$app"
fi

if [ -n "$INPUT_ENV_VARS" ]; then
  for ENV_VAR in $(echo "$INPUT_ENV_VARS" | tr " " "\n"); do
    env_vars="$env_vars --env ${ENV_VAR}"
  done
fi

# Attach postgres cluster to the app if specified.
if [ -n "$INPUT_POSTGRES" ]; then
  db_name=""
  [ -n "$INPUT_POSTGRES_DB_NAME" ] && db_name="--database-name ${INPUT_POSTGRES_DB_NAME}"
  # Fly doesn't provide a command to list DB attachments, so instead, we test whether
  # the Postgres server's user list contains the review app's name (this works because
  # when you attach an app the default username is the app's name - with hyphens replaced
  # by underscores).
  #
  # The list call sometimes fails on the private network. Grep would then find no user and
  # the attach would run twice, so retry the call and check its output before the grep.
  attempt=1
  until users=$(flyctl postgres users list -a "$INPUT_POSTGRES") && [ -n "$users" ]; do
    if [ "$attempt" -ge 3 ]; then
      echo "$INPUT_POSTGRES did not return its user list after $attempt attempts."
      exit 1
    fi
    attempt=$((attempt + 1))
    sleep 10
  done

  if echo "$users" | grep -q "$(echo "$app" | sed 's/-/_/g')"; then
    echo "$INPUT_POSTGRES already attached to $app"
  else
    # shellcheck disable=SC2086 # we want word splitting
    flyctl postgres attach "$INPUT_POSTGRES" --app "$app" --yes ${db_name}
  fi
fi

# Trigger the deploy of the new version.
echo "Contents of config $config file: " && cat "$config"

deploy_options=$INPUT_DEPLOY_OPTIONS
if [ "$INPUT_PRIVATE_APP" = "true" ]; then
  deploy_options="${deploy_options} --no-public-ips"
fi

vm_sizing_options="--vm-cpu-kind ${INPUT_CPUKIND} --vm-cpus ${INPUT_CPU} --vm-memory ${INPUT_MEMORY}"
[ -n "$INPUT_VMSIZE" ] && vm_sizing_options="--vm-size ${INPUT_VMSIZE}"
# shellcheck disable=SC2086 # we want word splitting
set -f &&
  IFS=' ' flyctl deploy --config "$config" --app "$app" \
    --regions "$region" \
    $image_arg \
    --strategy immediate \
    --ha="$INPUT_HA" \
    ${build_args} \
    ${build_secrets} \
    ${env_vars} \
    ${vm_sizing_options} \
    ${deploy_options}
set +f

flyctl status --app "$app" --json >status.json
appid=$(jq -r .ID status.json)

if [ -n "$INPUT_FLYCAST_INTO_ORG" ]; then
  org_contains_flycast="$(flyctl ips list --app "$app" -j | jq -r "[ .[].Network.Organization.Slug ] | any(index(\"${INPUT_FLYCAST_INTO_ORG}\"))")"

  if [ "$org_contains_flycast" = "false" ]; then
    flyctl ips allocate-v6 --app "${app}" \
      --private \
      --org "${INPUT_FLYCAST_INTO_ORG}"
  fi

  hostname="${app}.flycast"
  url="http://${hostname}"
elif [ "$INPUT_FLYCAST" = "true" ]; then
  flyctl ips allocate-v6 --app "${app}" --private || true

  hostname="${app}.flycast"
  url="http://${hostname}"
else
  hostname="$(jq -r .Hostname status.json)"
  url="https://${hostname}"
fi

{
  echo "hostname=$hostname"
  echo "url=$url"
  echo "id=$appid"
  echo "name=$app"
} >>"$GITHUB_OUTPUT"
