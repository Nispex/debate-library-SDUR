import { useMemo } from 'react';
import { Bar, BarChart, CartesianGrid, ResponsiveContainer, Tooltip, XAxis, YAxis } from 'recharts';
import type { Language, Position } from '../types/domain';
import { POSITIONS } from '../types/domain';
import { pointsFor, yearOf } from '../lib/debates';
import { useLibraryData } from '../lib/useLibraryData';
import { isMockDataSource } from '../services/debateRepository';

const COLORS = ['#287c70', '#2454a6', '#ba4815', '#caa34c'];
type ChartRow = Record<string, string | number>;
function AnalyticsChart({ title, data, categoryKey, sampleSize, color }: { title: string; data: ChartRow[]; categoryKey: string; sampleSize: number; color: string }) {
  return <section className="chart-box"><h2>{title}</h2><p>n = {sampleSize}{isMockDataSource ? ' · demo records' : ' records'} in this measure</p>{data.length ? <div className="analytics-chart"><ResponsiveContainer width="100%" height="100%"><BarChart data={data} margin={{ top: 10, right: 8, left: -22, bottom: 0 }}><CartesianGrid strokeDasharray="3 3" vertical={false} stroke="#d8d0bd"/><XAxis dataKey={categoryKey} tick={{ fontSize: 11, fill: '#716f65' }} axisLine={false} tickLine={false}/><YAxis allowDecimals={false} tick={{ fontSize: 10, fill: '#716f65' }} axisLine={false} tickLine={false}/><Tooltip contentStyle={{ border: '1px solid #d8d0bd', background: '#faf8f1', borderRadius: 0, fontSize: 12 }}/><Bar dataKey="count" fill={color} radius={[2, 2, 0, 0]}/></BarChart></ResponsiveContainer></div> : <div className="empty chart-empty">No recorded values in this sample.</div>}</section>;
}

export default function Analytics() {
  const { debates, participations, loading, error } = useLibraryData();
  const scores = pointsFor(participations);
  const winningSide = (debate: typeof debates[number]) => debate.outcomes.find((outcome) => outcome.placement === 1)?.sideCode ?? debate.first;
  const winnerCount = debates.filter((debate) => Boolean(winningSide(debate))).length;
  const languageCount = debates.filter((debate) => Boolean(debate.language)).length;
  const yearData = useMemo(() => [...new Set(debates.map(yearOf).filter((year): year is number => year !== null))].sort((a, b) => a - b).map((year) => ({ year: String(year), count: debates.filter((debate) => yearOf(debate) === year).length })), [debates]);
  const languageData: ChartRow[] = (['English', 'Spanish'] as Language[]).map((language) => ({ language, count: debates.filter((debate) => debate.language === language).length }));
  const winnerData: ChartRow[] = [...new Set(debates.map(winningSide).filter((side): side is string => side !== null))].sort().map((team) => ({ team, count: debates.filter((debate) => winningSide(debate) === team).length }));
  const positionData: ChartRow[] = POSITIONS.map((position: Position) => ({ position, count: participations.filter((part) => part.position === position).length }));
  const scoreData: ChartRow[] = [{ range: '≤74', count: scores.filter((score) => score <= 74).length }, { range: '74.1–76', count: scores.filter((score) => score > 74 && score <= 76).length }, { range: '76.1–78', count: scores.filter((score) => score > 76 && score <= 78).length }, { range: '>78', count: scores.filter((score) => score > 78).length }];

  return <div className="wrap"><header className="page-header"><div className="eyebrow">Reading the room / 03</div><h1 className="page-title">Library analytics</h1><p className="page-intro">Patterns across the shared {isMockDataSource ? 'mock ' : ''}library. Counts are sample sizes, unknown results remain excluded, and missing speaker points are omitted.</p></header>
    {error ? <div className="error" role="alert">{error}</div> : loading ? <div className="empty" role="status">Loading analytics from {isMockDataSource ? 'the demo ' : 'the '}library…</div> : <>
      <div className="stats"><div className="stat"><strong>{debates.length}</strong><span>{isMockDataSource ? 'DEBATES IN SAMPLE' : 'DEBATES IN LIBRARY'}</span></div><div className="stat"><strong>{winnerCount}/{debates.length}</strong><span>WITH RECORDED FIRST PLACE</span></div><div className="stat"><strong>{scores.length}</strong><span>AVAILABLE SPEAKER SCORES</span></div></div>
      <div className="analytics-grid"><AnalyticsChart title="Debates by year" data={yearData} categoryKey="year" sampleSize={debates.filter((debate) => yearOf(debate) !== null).length} color={COLORS[0]}/><AnalyticsChart title="Debates by language" data={languageData} categoryKey="language" sampleSize={languageCount} color={COLORS[1]}/><AnalyticsChart title="Winning team / bench distribution" data={winnerData} categoryKey="team" sampleSize={winnerCount} color={COLORS[2]}/><AnalyticsChart title="Participation by position" data={positionData} categoryKey="position" sampleSize={participations.filter((participation) => participation.position !== null).length} color={COLORS[0]}/><AnalyticsChart title="Available speaker-point distribution" data={scoreData} categoryKey="range" sampleSize={scores.length} color={COLORS[3]}/></div>
      {isMockDataSource && <p className="demo-note analytics-note">All metrics are calculated from {debates.length} {isMockDataSource ? 'demo ' : ''}debates, {participations.length} participation records and {scores.length} non-null speaker scores. Unknown first-place results and null points are excluded from their respective measures.</p>}
    </>}
  </div>;
}
