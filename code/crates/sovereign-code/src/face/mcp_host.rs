// SPDX-License-Identifier: AGPL-3.0-or-later
//! Code's two MCP ports (phase-b pb-code-server): [`CodeTools`], the host
//! kit's tool host over code's registry, and [`CodeCallLog`], its call log
//! over the NoteStore that `svrn reflect` and the pattern matcher read. The
//! ToolRegistry half of a call is sovereign-contracts' `mcp_host`, the one
//! svrn's daemon runs too; what code exposes is code's own list,
//! [`crate::mcp_surface`]. Moved with code's face from sovereign-cli-dev's
//! `project_cmd::mcp_host` (pb-code-daemon-exit), which re-exports both.

use std::path::PathBuf;
use std::sync::Arc;

use corpus_engine_notes::mining::patterns::ToolPatternMatcher;
use corpus_engine_notes::NoteStore;
use host_kit::mcp::{McpCallLog, McpRequestContext, McpToolHost, ToolOutcome};
use serde_json::Value;
use sovereign_contracts::mcp_host::{call_log_tag, call_registry_tool};
use sovereign_contracts::ToolRegistry;

use crate::mcp_surface::{is_mcp_exposed, render_tools_list_gated_by, resolve_alias};

/// Tools a host names as unavailable: left off `tools/list`, and a call that
/// still names one is told why rather than started. For a host that cannot
/// serve them for now, as `svrn code mcp` beside a model that takes the whole
/// machine: `solve` would start a job and fail later for want of a model.
#[derive(Clone, Debug, Default)]
pub struct RefusedTools {
    /// Canonical tool ids.
    pub ids: Vec<String>,
    /// What the agent reads: why, and what brings them back.
    pub why: String,
}

impl RefusedTools {
    fn holds(&self, name: &str) -> bool {
        let canonical = resolve_alias(name);
        self.ids.iter().any(|id| id == canonical)
    }
}

/// Code's registry over MCP. `tools/list` is spec-gated on `feature_root`:
/// `spec` and `drift` appear only once the project has a spec. A connection
/// that names a corpus (`x-svrn-corpus`) is admitted only when `indexes_dir`
/// holds that code corpus.
pub struct CodeTools {
    pub(crate) tools: Arc<ToolRegistry>,
    pub(crate) session_id: String,
    pub(crate) feature_root: Option<PathBuf>,
    pub(crate) indexes_dir: PathBuf,
    pub(crate) refused: RefusedTools,
}

impl McpToolHost for CodeTools {
    fn instructions(&self) -> Option<String> {
        None
    }

    fn list(&self, ctx: &McpRequestContext) -> Value {
        let mut listed = render_tools_list_gated_by(
            &self.tools.descriptors(),
            self.feature_root.as_deref(),
            ctx.read_only,
            is_mcp_exposed,
        );
        listed.retain(|tool| !tool["name"].as_str().is_some_and(|n| self.refused.holds(n)));
        Value::Array(listed)
    }

    fn admit(&self, ctx: &McpRequestContext) -> Result<(), String> {
        crate::admit_corpus(&self.indexes_dir, ctx.corpus.as_deref()).map_err(|why| {
            format!(
                "{}: {why}",
                sovereign_contracts::oicp::mcp::MCP_CORPUS_HEADER
            )
        })
    }

    async fn call(&self, name: &str, args: &Value, ctx: &McpRequestContext) -> Option<ToolOutcome> {
        if self.refused.holds(name) {
            tracing::info!(target: "code", tool = name, "mcp: refused by this host, not run");
            return Some(ToolOutcome::refusal(format!(
                "{}: not available on this host: {}",
                resolve_alias(name),
                self.refused.why
            )));
        }
        call_registry_tool(
            &self.tools,
            resolve_alias(name),
            args,
            &self.session_id,
            ctx,
            is_mcp_exposed,
        )
        .await
    }
}

/// Every executed call goes to NoteStore's tool_call_log under this run's
/// session, then through the [`ToolPatternMatcher`], whose rules key on code
/// tool ids. Fire-and-forget: a log failure never touches the answer.
pub struct CodeCallLog {
    pub(crate) notes: Arc<NoteStore>,
    pub(crate) session_id: Arc<String>,
    pub(crate) matcher: Arc<ToolPatternMatcher>,
}

impl McpCallLog for CodeCallLog {
    fn record(&self, tool: &str, outcome: &ToolOutcome, ctx: &McpRequestContext) {
        let Some(tag) = call_log_tag(outcome) else {
            tracing::debug!(tool, "mcp: no tool executed, nothing logged");
            return;
        };
        let tool = resolve_alias(tool).to_string();
        let notes = Arc::clone(&self.notes);
        let session = Arc::clone(&self.session_id);
        let matcher = Arc::clone(&self.matcher);
        let caller = ctx.caller.clone();
        tokio::spawn(async move {
            if let Err(e) = notes
                .log_tool_call_by(&session, &tool, tag, caller.as_deref())
                .await
            {
                tracing::debug!(tool = %tool, error = %e, "mcp: tool_call_log write failed");
            }
            matcher.observe_and_record(session.as_str(), None).await;
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn host(refused: RefusedTools) -> CodeTools {
        CodeTools {
            tools: Arc::new(ToolRegistry::new()),
            session_id: "test".to_string(),
            feature_root: None,
            indexes_dir: PathBuf::new(),
            refused,
        }
    }

    #[tokio::test]
    async fn a_refused_tool_is_told_why_and_runs_nothing() {
        let host = host(RefusedTools {
            ids: vec!["solve".to_string()],
            why: "no model on this host".to_string(),
        });
        let outcome = host
            .call("solve", &Value::Null, &McpRequestContext::default())
            .await
            .expect("a refused tool still answers");
        assert!(outcome.is_error);
        assert!(
            outcome.text.contains("no model on this host"),
            "{}",
            outcome.text
        );
        // `audit: None` is how the call log knows no tool executed.
        assert!(outcome.audit.is_none());
    }

    #[tokio::test]
    async fn a_host_that_refuses_nothing_passes_the_call_on() {
        let host = host(RefusedTools::default());
        let outcome = host
            .call("solve", &Value::Null, &McpRequestContext::default())
            .await;
        assert!(
            outcome.map_or(true, |o| !o.text.contains("not available on this host")),
            "no refusal was configured"
        );
    }
}
