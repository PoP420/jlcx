import { useEffect, useMemo, useState } from "react";
import { Link } from "react-router-dom";
import { daysBetween, formatCurrency, formatDate, todayIso } from "../lib/calculator";
import { fetchSmsDueRows, maskPhone, type SmsDueRow } from "../lib/smsService";

interface SmsDuesPageProps {
  mode: "upcoming" | "overdue";
}

export function SmsDuesPage({ mode }: SmsDuesPageProps) {
  const [rows, setRows] = useState<SmsDueRow[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const today = todayIso();
  const [month, setMonth] = useState(mode === "upcoming" ? today.slice(0, 7) : "all");
  const isUpcoming = mode === "upcoming";

  useEffect(() => {
    let active = true;
    void fetchSmsDueRows().then((result) => {
      if (!active) return;
      if (result.error) setError(result.error);
      else setRows(result.data ?? []);
      setLoading(false);
    });
    return () => { active = false; };
  }, []);

  const dueRows = useMemo(() => rows.filter((row) => {
    const isOverdue = row.dueOn < today;
    return isUpcoming ? !isOverdue : isOverdue;
  }), [rows, today, isUpcoming]);
  const months = useMemo(() => {
    const values = new Set(dueRows.map((row) => row.dueOn.slice(0, 7)));
    if (isUpcoming) values.add(today.slice(0, 7));
    return [...values].sort();
  }, [dueRows, isUpcoming, today]);
  const visibleRows = useMemo(() => month === "all" ? dueRows : dueRows.filter((row) => row.dueOn.startsWith(month)), [dueRows, month]);
  const totalRemaining = visibleRows.reduce((sum, row) => sum + row.amountRemaining, 0);

  return <div className="page sms-dues-page">
    <header className="page-header">
      <p className="brand">Jamo Lending Corp</p>
      <h1 className="page-title">{isUpcoming ? "Upcoming Dues" : "Overdue Installments"}</h1>
      <p className="page-subtitle">Review unpaid monthly installments across active loan accounts.</p>
    </header>

    <nav className="sms-dues-tabs" aria-label="Repayment views">
      <Link to="/sms" className="sms-dues-tab">SMS Reminders</Link>
      <Link to="/sms/upcoming" className={`sms-dues-tab${isUpcoming ? " sms-dues-tab-active" : ""}`}>Upcoming Dues</Link>
      <Link to="/sms/overdues" className={`sms-dues-tab${!isUpcoming ? " sms-dues-tab-active" : ""}`}>Overdues</Link>
    </nav>

    {error && <div className="alert" role="alert">{error}</div>}

    <section className="sms-dues-summary">
      <article className="metric-card"><span>{isUpcoming ? "Upcoming installments" : "Overdue installments"}</span><strong>{visibleRows.length}</strong><small>{month === "all" ? "All months" : monthLabel(month)}</small></article>
      <article className="metric-card"><span>Accounts represented</span><strong>{new Set(visibleRows.map((row) => row.loanId)).size}</strong><small>Active accounts with unpaid dues</small></article>
      <article className="metric-card"><span>Remaining due</span><strong>{formatCurrency(totalRemaining)}</strong><small>Includes unpaid penalty amounts where assessed</small></article>
    </section>

    <section className="panel">
      <div className="panel-header sms-dues-panel-header">
        <div><p className="eyebrow">Repayment schedule</p><h2>{isUpcoming ? "Upcoming monthly dues" : "Unpaid overdue dues"}</h2></div>
        <label className="sms-dues-month"><span>Month</span><select className="input filter-select" value={month} onChange={(event) => setMonth(event.target.value)}>
          {!isUpcoming && <option value="all">All months</option>}
          {months.map((value) => <option key={value} value={value}>{monthLabel(value)}</option>)}
        </select></label>
      </div>
      {loading ? <p className="workspace-loading">Loading repayment schedule…</p> : visibleRows.length === 0 ? <div className="workspace-empty compact-empty"><span>{isUpcoming ? "◷" : "✓"}</span><h3>{isUpcoming ? "No upcoming dues for this month" : "No unpaid overdue installments"}</h3><p>{isUpcoming ? "Upcoming installments for active accounts will appear here." : "Past due installments with a remaining balance will appear here."}</p></div> : <div className="table-scroll"><table className="workspace-table sms-dues-table">
        <thead><tr><th>Borrower / account</th><th>Due date</th><th>Monthly due</th><th>Remaining</th><th>Account status</th><th>Collector</th><th>Actions</th></tr></thead>
        <tbody>{visibleRows.map((row) => {
          const lateDays = Math.max(0, daysBetween(row.dueOn, today));
          return <tr key={row.installmentId}>
            <td><Link className="table-person" to={`/loans/${row.loanId}`}><strong>{row.borrowerName}</strong><small>{row.accountType === "daily" ? "Daily" : "In-house"} · installment {row.installmentNo}{row.borrowerPhone ? ` · ${maskPhone(row.borrowerPhone)}` : " · No phone"}</small></Link></td>
            <td className={!isUpcoming ? "overdue-text" : ""}>{formatDate(row.dueOn)}{!isUpcoming && <small className="sms-due-subtext">{lateDays} {lateDays === 1 ? "day" : "days"} overdue</small>}</td>
            <td>{formatCurrency(row.scheduledAmount)}</td><td><strong>{formatCurrency(row.amountRemaining)}</strong></td>
            <td><span className={`status-chip ${isUpcoming ? "status-pending" : "status-overdue"}`}>{row.status === "partial" ? "partial" : isUpcoming ? "upcoming" : "overdue"}</span></td>
            <td>{row.collectorName ?? "—"}</td>
            <td><div className="sms-due-actions"><Link className="button-secondary button-link" to={`/sms?loanId=${row.loanId}`}>Prepare SMS</Link><Link className="row-open" aria-label={`Open account for ${row.borrowerName}`} to={`/loans/${row.loanId}`}>↗</Link></div></td>
          </tr>;
        })}</tbody>
      </table></div>}
    </section>
    <footer className="footer">Amounts show the unpaid principal, interest, and assessed penalty for each installment.</footer>
  </div>;
}

function monthLabel(month: string): string {
  const [year, number] = month.split("-").map(Number);
  return new Date(year, number - 1, 1).toLocaleDateString("en-PH", { month: "long", year: "numeric" });
}
