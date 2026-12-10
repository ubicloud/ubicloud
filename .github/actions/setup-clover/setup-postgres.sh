#!/bin/bash
set -euxo pipefail

# Drop the clusters of other PostgreSQL versions on the runner image, so
# that the PostgreSQL 17 cluster gets the default port
pg_lsclusters -h | while read -r version cluster _; do
  [ "$version" = 17 ] || sudo -u postgres pg_dropcluster "$version" "$cluster" --stop
done
# Install PostgreSQL. The runner image already has all of its dependencies,
# so update only the package list of the PostgreSQL repository.
curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc | sudo tee /etc/apt/keyrings/pgdg.asc > /dev/null
sudo sh -c 'echo "deb [signed-by=/etc/apt/keyrings/pgdg.asc] http://apt.postgresql.org/pub/repos/apt $(lsb_release -cs)-pgdg main" > /etc/apt/sources.list.d/pgdg.list'
sudo apt-get update -o Dir::Etc::sourcelist=sources.list.d/pgdg.list -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0
sudo NEEDRESTART_SUSPEND=1 apt-get install -y postgresql-17 postgresql-client-17
# The Ubuntu 26.04 runner image does not create the cluster on install
[ -d /etc/postgresql/17/main ] || sudo pg_createcluster 17 main
# Allow runner user to access PostgreSQL. Keep postgres user access for the
# startup check of pg_ctlcluster, which retries for seconds when it fails.
echo 'runner_map postgres postgres
runner_map runner postgres
runner_map runner clover
runner_map runner clover_password' | sudo tee -a /etc/postgresql/17/main/pg_ident.conf > /dev/null
sudo sed -i '1i local   all   all   peer map=runner_map' /etc/postgresql/17/main/pg_hba.conf
# The test database does not need to survive a crash
echo 'fsync = off
synchronous_commit = off
full_page_writes = off' | sudo tee /etc/postgresql/17/main/conf.d/ci.conf > /dev/null
sudo systemctl restart postgresql
until pg_isready -q; do sleep 1; done
