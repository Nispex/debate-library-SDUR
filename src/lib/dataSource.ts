export type DataSource = 'mock' | 'supabase';

export function resolveDataSource(value: string | undefined): DataSource {
  if (value === undefined || value === 'supabase') return 'supabase';
  if (value === 'mock') return 'mock';
  throw new Error(`Invalid VITE_DATA_SOURCE "${value}". Use "supabase" or "mock".`);
}
