# Debate Library

An editorial debate archive frontend built with React, TypeScript, Vite, Tailwind CSS, React Router, Lucide and Recharts.

## Run locally

Requirements: Node.js 20 or newer and npm.

```sh
npm install
cp -n .env.example .env.local  # only creates .env.local if it does not exist
# If needed, add the Supabase project URL and public anon/publishable key to .env.local
npm run dev
```

Open the local URL printed by Vite, usually http://localhost:5173. Run `npm run build` for a production build and `npm run preview` to serve it locally.

## Data source configuration

Supabase is the default source. Set `VITE_DATA_SOURCE=supabase`, or omit the variable. To use the invented local fixtures, set `VITE_DATA_SOURCE=mock`. Restart Vite after changing environment variables. If Supabase configuration or queries fail, the app shows an error; it never silently substitutes mock records.

The browser uses only `VITE_SUPABASE_ANON_KEY` (the public anon/publishable key) and read-only `SELECT` queries. Never put a service role key or secret key in Vite environment variables.

## Supabase repository queries

The Supabase repository loads `debates`, `debate_formats`, `debate_sides`, `speaking_positions`, `persons`, `participations`, `debate_outcomes`, and all adjudications in parallel. It exposes Chair, Panel and Trainee records to unified person profiles. Each table is paged in batches of 1,000 rows. It reconstructs relations in one shared snapshot to avoid N+1 requests. It does not query aliases or private import/staging tables. `placement` determines the four ranking fields; `advanced` is not used as a rank.

## Mock data

`src/data/mockDebates.ts` retains invented fixtures for development and demonstration. They are not historical records. In mock mode, those fixtures have no verified debate recordings. Null scores, incomplete results, and absent identity metadata remain missing rather than being inferred.

## Architecture

- `src/types/domain.ts`: debate, person, participation and adjudication types.
- `src/services/debateRepository.ts`: shared repository contract and explicit mock/Supabase selector.
- `src/services/supabaseDebateRepository.ts`: public read-only Supabase adapter.
- `src/services/supabaseTransforms.ts`: nullable row mapping and relationship reconstruction.
- `src/lib/supabase.ts`: configured Supabase client; fails clearly when URL/key are absent.
- `src/lib/useLibraryData.ts`: shared loading, error, debates, people, speaking participations and adjudications.
- `src/pages/`: Home, Explore, Debate Detail, Speakers, Speaker Profile and Analytics.

Google Sheets ingestion, authentication, administrative features and write access are out of scope. A later sprint can feed validated records into the canonical tables without changing this read-only UI contract.

## Google Sheets connectivity check

This standalone Python check reads metadata and cell values from the four approved Sheets using the service account in `credentials/google-service-account.json`. The script only requests the Sheets read-only scope, reports headers and counts (not row contents), and continues to the next source if one fails. Keep the credentials file private; `credentials/` is ignored by Git.

From the repository root, run the check with `uv`. It creates or syncs `.venv` from `pyproject.toml` automatically:

```sh
uv run python scripts/test_google_sheets.py
```

To prepare the environment without running the check, use `uv sync`.

The command exits with a non-zero status if credentials cannot be loaded or any source fails. It does not write to Google Sheets or Supabase.
