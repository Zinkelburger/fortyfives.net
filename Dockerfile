FROM docker.io/hexpm/elixir:1.20.5-erlang-29.1.3-alpine-3.24.4@sha256:f6f8f3ee86a523d4e97d8bbb584ff625a831c1258cbac1b97f6735696373f93d

# Install build dependencies
RUN apk update && \
    apk upgrade --no-cache && \
    apk add --no-cache \
      build-base \
      git \
      bash \
      inotify-tools \
      sqlite

RUN addgroup -S app && adduser -S -G app -h /home/app app

# Set the working directory inside the container
WORKDIR /app
RUN chown app:app /app
USER app

# Install hex, rebar, and the Phoenix framework itself
RUN mix local.hex --force && \
    mix local.rebar --force

# Copy over all the necessary application files and directories
COPY --chown=app:app config/ config/
COPY --chown=app:app lib/ lib/
COPY --chown=app:app priv/ priv/
COPY --chown=app:app assets/ assets/
COPY --chown=app:app mix.exs .
COPY --chown=app:app mix.lock .

# Fetch the application dependencies and compile the app
RUN mix do deps.get, deps.compile, compile

# Build the stylesheet and script into the image. Left to the dev server's
# watchers, they were downloaded and built only once the container ran, after
# the pages already answered: a check that started by then saw them unstyled.
RUN mix assets.setup && mix assets.build

# Digest the static assets
RUN mix phx.digest

# Copy the entrypoint script to the container
COPY --chown=app:app entrypoint.sh /app/entrypoint.sh

# Make the script executable
RUN chmod +x /app/entrypoint.sh

# Expose port 4000 for the app
EXPOSE 4000

# Use the entrypoint script to run migrations and then start the Phoenix server
ENTRYPOINT ["/app/entrypoint.sh"]
