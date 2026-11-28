/**
 * @name Print local flow
 * @description Produces a representation of the local data flow graph of the
 *              function or toplevel at the selected position of a file, with
 *              the kind of each step: value, taint, store or read of a
 *              content.
 * @id js/print-local-flow
 * @kind graph
 * @tags ide-contextual-queries/print-local-flow
 */

import javascript
import IDEContextual
private import semmle.javascript.dataflow.internal.DataFlowPrivate as DataFlowPrivate
private import semmle.javascript.dataflow.internal.TaintTrackingPrivate as TaintTrackingPrivate

external string selectedSourceFile();

external int selectedSourceLine();

external int selectedSourceColumn();

/** Holds if `container` spans the selected position of the selected file. */
private predicate spansSelectedPosition(StmtContainer container) {
  exists(int startLine, int startColumn, int endLine, int endColumn, int line, int column |
    container.getFile() = getFileBySourceArchiveName(selectedSourceFile()) and
    container.getLocation().hasLocationInfo(_, startLine, startColumn, endLine, endColumn) and
    line = selectedSourceLine() and
    column = selectedSourceColumn()
  |
    (
      startLine < line
      or
      startLine = line and startColumn <= column
    ) and
    (
      line < endLine
      or
      line = endLine and column <= endColumn
    )
  )
}

/** Gets the innermost function or toplevel at the selected position. */
private StmtContainer selectedContainer() {
  spansSelectedPosition(result) and
  not exists(StmtContainer inner |
    spansSelectedPosition(inner) and inner.getEnclosingContainer+() = result
  )
}

private predicate selected(DataFlow::Node node) { node.getContainer() = selectedContainer() }

/** Holds if `node` is left out of path explanations, like SSA and summary nodes. */
private predicate hidden(DataFlow::Node node) {
  selected(node) and DataFlowPrivate::nodeIsHidden(node)
}

/** Holds if there is a step of the given `kind` from `pred` to `succ`. */
private predicate step(DataFlow::Node pred, DataFlow::Node succ, string kind) {
  selected(pred) and
  selected(succ) and
  (
    DataFlowPrivate::simpleLocalFlowStep(pred, succ) and kind = "value"
    or
    TaintTrackingPrivate::defaultAdditionalTaintStep(pred, succ) and
    not DataFlowPrivate::simpleLocalFlowStep(pred, succ) and
    kind = "taint"
    or
    exists(DataFlow::ContentSet c | DataFlowPrivate::storeStep(pred, c, succ) | kind = "store " + c)
    or
    exists(DataFlow::ContentSet c | DataFlowPrivate::readStep(pred, c, succ) | kind = "read " + c)
  )
}

private predicate hiddenValueStep(DataFlow::Node pred, DataFlow::Node succ) {
  hidden(pred) and hidden(succ) and step(pred, succ, "value")
}

/**
 * Holds if there is a step of the given `kind` between shown nodes, possibly
 * through value steps between hidden ones.
 */
private predicate shownStep(DataFlow::Node pred, DataFlow::Node succ, string kind) {
  not hidden(pred) and
  not hidden(succ) and
  (
    step(pred, succ, kind)
    or
    exists(DataFlow::Node h1, DataFlow::Node h2, string k1, string k2 |
      step(pred, h1, k1) and
      hidden(h1) and
      hiddenValueStep*(h1, h2) and
      step(h2, succ, k2)
    |
      if k1 = "value"
      then kind = k2
      else
        if k2 = "value" or k2 = k1
        then kind = k1
        else kind = k1 + ", " + k2
    )
  )
}

query predicate nodes(DataFlow::Node node, string key, string value) {
  (shownStep(node, _, _) or shownStep(_, node, _)) and
  key = "semmle.label" and
  value = node.toString()
}

query predicate edges(DataFlow::Node pred, DataFlow::Node succ, string key, string value) {
  shownStep(pred, succ, _) and
  key = "semmle.label" and
  value = strictconcat(string kind | shownStep(pred, succ, kind) | kind, " | ")
}
