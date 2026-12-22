FROM docker.io/library/ruby:4.0.10-alpine3.23 AS bundler
# Install build dependencies
# - build-base, git, curl: To ensure certain gems can be compiled
# - postgresql-dev: Required for postgresql gem
RUN apk update --no-cache && \
    apk add build-base git curl postgresql-dev libffi-dev --no-cache
WORKDIR /app
COPY Gemfile Gemfile.lock ./

RUN bundle install


FROM docker.io/library/ruby:4.0.10-alpine3.23
# Install runtime dependencies
# - tzdata: The public-domain time zone database
# - curl: Required for healthcheck and some basic operations
# - postgresql-client: Required for postgresql gem at runtime
# - gcompat: Required for nokogiri gem at runtime. https://nokogiri.org/tutorials/installing_nokogiri.html#linux-musl-error-loading-shared-library
# - foreman: Helps to start different parts of app based on Procfile
# - jemalloc: Reduces memory fragmentation; arch-independent path on Alpine
ENV JEMALLOC_PATH=/usr/lib/libjemalloc.so.2
RUN apk update --no-cache && \
    apk add tzdata curl postgresql-client gcompat libffi jemalloc --no-cache && \
    test -f "$JEMALLOC_PATH" && \
    gem install foreman

RUN adduser -D ubicloud && \
    mkdir /app && \
    chown ubicloud:ubicloud /app
# Don't use root to run our app as extra line of defense
USER ubicloud
WORKDIR /app

# Copy installed gems from the bundler stage
COPY --from=bundler /usr/local/bundle/ /usr/local/bundle/
COPY --chown=ubicloud . /app

# Fail the build if net-ssh cannot offer ML-KEM, for example when net-ssh-ext did not load.
RUN ruby -e 'require "bundler/setup"; require "net/ssh"; kex = Net::SSH::Transport::Algorithms::DEFAULT_ALGORITHMS[:kex]; abort("net-ssh offers no ML-KEM: #{Net::SSH::ExtLoader::ERROR.inspect}") unless kex.first == "mlkem768x25519-sha256"'

ENV RACK_ENV=production
ENV PORT=3000
ENV LD_PRELOAD=${JEMALLOC_PATH}
ENV MALLOC_CONF=narenas:2,background_thread:true

EXPOSE 3000

CMD ["foreman", "start"]
