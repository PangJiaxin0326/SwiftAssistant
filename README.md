# SwiftAssistant

SwiftAssistant is a Vapor server that turns a natural-language Apple API question into a short list of likely SDK candidates.

It follows this pipeline:

1. Accept the user's need over HTTP.
2. Ask an LLM hosted in LM Studio at `http://localhost:1234/v1/chat/completions` for likely symbol keywords and package names.
3. Query the official Apple Developer site at `https://developer.apple.com/documentation/` by searching the public Apple Developer search page and fetching the matching DocC JSON payloads.
4. Send the fetched definitions back to the LLM and ask it to rank at most 3 candidates with short usage snippets.
5. Return the result to the caller.

If Apple documentation lookup fails or cannot be parsed, the server deliberately falls back to dummy placeholder results rather than failing the whole request.

## Features

- Vapor API server with a single query workflow.
- PostgreSQL-backed API index for queried live Apple symbols.
- Official Apple documentation lookup using Apple search HTML plus DocC JSON exports.
- LM Studio integration for keyword extraction and final ranking.
- Swift Testing coverage with mocked outbound HTTP.
- In-memory SQLite for fast isolated test execution while production stays on PostgreSQL.

## Requirements

- Swift 6.2 or later. The project has been exercised with Swift 6.3.
- PostgreSQL for non-test environments.
- LM Studio running locally with an OpenAI-compatible chat completions endpoint on `localhost:1234`.

## Configuration

The server uses these environment variables:

- `DATABASE_HOST` default `localhost`
- `DATABASE_PORT` default `5432`
- `DATABASE_USERNAME` default `vapor_username`
- `DATABASE_PASSWORD` default `vapor_password`
- `DATABASE_NAME` default `vapor_database`
- `AUTO_MIGRATE_ON_BOOT` default `true` for `.development` and `.testing`, default `false` for `.production`
- `LM_STUDIO_CHAT_COMPLETIONS_URL` default `http://localhost:1234/v1/chat/completions`
- `LM_STUDIO_MODEL` default `local-model`
- `OUTBOUND_REQUEST_TIMEOUT` default `15`
- `MAX_KEYWORDS_PER_PACKAGE` default `3`
- `MAX_DEFINITIONS_TO_FETCH` default `6`

## Running PostgreSQL

The included [docker-compose.yml](/Users/jiaxinpang/Projects/Services/SwiftAssistant/docker-compose.yml) starts PostgreSQL for the server.

```bash
docker compose up db
```

For a clean local bootstrap that starts PostgreSQL and runs migrations:

```bash
./scripts/bootstrap-postgres.sh
```

To rebuild PostgreSQL from scratch and wipe the existing volume:

```bash
./scripts/rebuild-postgres.sh
```

After that, run the app normally:

```bash
swift run SwiftAssistant serve --env production
```

The Docker Compose setup now:

- persists Postgres data at the correct container path
- waits for Postgres health before app and migration jobs start
- runs the app with `AUTO_MIGRATE_ON_BOOT=true` inside Docker for local usage
- points `LM_STUDIO_CHAT_COMPLETIONS_URL` at `http://host.docker.internal:1234/v1/chat/completions` by default
- maps `host.docker.internal` to the host gateway so the container can reach LM Studio

If you run the Vapor app inside Docker too, remember that `localhost` inside the container is not your host machine. Point `LM_STUDIO_CHAT_COMPLETIONS_URL` at a host-reachable address such as `http://host.docker.internal:1234/v1/chat/completions` where appropriate.

## Build and Run

Build:

```bash
swift build
```

Run:

```bash
swift run SwiftAssistant serve --env production
```

For local development, boot-time migrations now run automatically unless you set `AUTO_MIGRATE_ON_BOOT=false`.

Run migrations:

```bash
swift run SwiftAssistant migrate --yes
```

## API

### `GET /`

Returns a small health payload that includes the configured Apple docs host and LM Studio endpoint.

### `POST /assistant/query`

Request body:

```json
{
  "need": "Download JSON data from a URL with async/await",
  "preferredPackages": ["Foundation"],
  "maxCandidates": 3
}
```

Response shape:

```json
{
  "normalizedNeed": "Download JSON data from a URL with async/await",
  "searchPlan": {
    "normalizedNeed": "Download JSON data from a URL with async/await",
    "keywords": [
      {
        "term": "URLSession",
        "confidence": 0.97,
        "reason": "Primary Foundation networking type"
      }
    ],
    "packages": [
      {
        "name": "Foundation",
        "confidence": 0.98,
        "reason": "URLSession lives in Foundation"
      }
    ],
    "strategyNote": "Search Foundation symbols that directly handle asynchronous network loading."
  },
  "fetchedDefinitions": [
    {
      "title": "URLSession",
      "packageName": "Foundation",
      "symbolKind": "Class",
      "declaration": "class URLSession",
      "abstract": "An object that coordinates a group of related, network data transfer tasks.",
      "overviewExcerpt": "Use URLSession to fetch data asynchronously from remote endpoints using async/await APIs such as data(from:).",
      "sourceURL": "https://developer.apple.com/documentation/foundation/urlsession",
      "source": "liveDocumentation",
      "matchedKeywords": ["URLSession"]
    }
  ],
  "candidates": [
    {
      "apiName": "URLSession",
      "packageName": "Foundation",
      "confidence": 0.98,
      "explanation": "URLSession is the main Foundation API for async network requests.",
      "codeSnippet": "let url = URL(string: \"https://example.com/data.json\")!\\nlet (data, _) = try await URLSession.shared.data(from: url)",
      "sourceURL": "https://developer.apple.com/documentation/foundation/urlsession"
    }
  ],
  "fallbackUsed": false
}
```

### `GET /assistant/index`

Returns the indexed live Apple APIs that were previously stored in PostgreSQL.

Only indexing metadata is stored:

- package name
- symbol name
- symbol kind
- documentation URL
- matched keywords
- query count
- first and last seen timestamps

No detailed documentation bodies or generated snippets are persisted.

## How Apple documentation lookup works

The server uses public Apple endpoints:

- Search discovery: `https://developer.apple.com/search/index.php?q=...&type=Documentation`
- Symbol details: `https://developer.apple.com/tutorials/data/documentation/... .json`

This is enough to discover matching documentation pages and fetch structured symbol details such as title, kind, abstract, module, and canonical documentation URL.

If Apple changes this format or blocks lookup, SwiftAssistant returns dummy fallback results instead of hard-failing the request.

## Testing

Run the test suite with:

```bash
swift test
```

Tests use Swift Testing and mocked outbound HTTP calls. They do not depend on a running LM Studio instance or a live PostgreSQL database.

## Project notes

- Production and development use PostgreSQL by default.
- The `.testing` environment automatically switches to in-memory SQLite for isolation and speed.
- The final candidate ranking still works if LM Studio returns malformed data, because the server falls back to a deterministic heuristic ranker.
