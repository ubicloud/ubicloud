#!/bin/bash
set -euxo pipefail

pg_version=18
conf_dir=/etc/postgresql/$pg_version/main

# Drop the clusters of other PostgreSQL versions on the runner image, so
# that the PostgreSQL $pg_version cluster gets the default port
pg_lsclusters -h | while read -r version cluster _; do
  [ "$version" = "$pg_version" ] || sudo -u postgres pg_dropcluster "$version" "$cluster" --stop
done
# The Ubuntu 26.04 runner image already has this PostgreSQL version. Update
# only the package list of the PostgreSQL repository.
if [ ! -x "/usr/lib/postgresql/$pg_version/bin/postgres" ]; then
  curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc | sudo tee /etc/apt/keyrings/pgdg.asc > /dev/null
  sudo sh -c 'echo "deb [signed-by=/etc/apt/keyrings/pgdg.asc] http://apt.postgresql.org/pub/repos/apt $(lsb_release -cs)-pgdg main" > /etc/apt/sources.list.d/pgdg.list'
  sudo apt-get update -o Dir::Etc::sourcelist=sources.list.d/pgdg.list -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0
  sudo NEEDRESTART_SUSPEND=1 apt-get install -y "postgresql-$pg_version" "postgresql-client-$pg_version"
fi
# The install creates no cluster when a newer PostgreSQL version is installed
[ -d "$conf_dir" ] || sudo pg_createcluster "$pg_version" main
# Allow runner user to access PostgreSQL. Keep postgres user access for the
# startup check of pg_ctlcluster, which retries for seconds when it fails.
echo 'runner_map postgres postgres
runner_map runner postgres
runner_map runner clover
runner_map runner clover_password' | sudo tee -a "$conf_dir/pg_ident.conf" > /dev/null
sudo sed -i '1i local   all   all   peer map=runner_map' "$conf_dir/pg_hba.conf"
# The test database does not need to survive a crash
echo 'fsync = off
synchronous_commit = off
full_page_writes = off' | sudo tee "$conf_dir/conf.d/ci.conf" > /dev/null
sudo systemctl restart postgresql
until pg_isready -q; do sleep 1; done
psql -U postgres -XAtc "SELECT version(), current_setting('port'), pg_encoding_to_char(encoding), datcollate FROM pg_database WHERE datname = 'template1'"
