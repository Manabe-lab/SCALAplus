# ============================================================================
# Marker identification algorithms for the MARKERS' IDENTIFICATION panel
#   (per-cluster, 1-vs-rest marker detection — NOT the 2-group DEG panel)
#
# Adds COSG (cosine-similarity specificity) and scran::findMarkers as
# selectable algorithms alongside Seurat FindAllMarkers / DElegate.
#
# Each function returns a data.frame normalized to the SAME schema that the
# existing code stores in seurat_object@misc$markers, so all downstream
# consumers (findMarkersTable, top_n heatmap, gProfiler enrichment,
# annotation) keep working unchanged:
#
#   columns: p_val, avg_log2FC, pct.1, pct.2, p_val_adj, cluster, gene
#            (+ avg_logFC for the "log(e)" ranking option,
#             + cosg_score for COSG)
#
# Statistical honesty (per project rules): COSG has no p-value -> p_val /
# p_val_adj are set to NA (not fabricated). logFC / pct are computed with
# Seurat::FoldChange for ranking compatibility and ARE real values.
# ============================================================================

# --- helper: real 1-vs-rest logFC + pct for a set of genes in one cluster ---
.marker_foldchange <- function(object, ident, genes, assay, slot) {
  fc <- tryCatch(
    Seurat::FoldChange(object, ident.1 = ident, features = genes,
                       assay = assay, slot = slot),
    error = function(e) NULL
  )
  n <- length(genes)
  if (is.null(fc)) {
    return(list(avg_log2FC = rep(NA_real_, n),
                pct.1 = rep(NA_real_, n), pct.2 = rep(NA_real_, n)))
  }
  fc <- fc[genes, , drop = FALSE]
  l2 <- if ("avg_log2FC" %in% colnames(fc)) fc[["avg_log2FC"]] else {
    cn <- grep("log2.*fc|avg_log2fc", colnames(fc), ignore.case = TRUE,
               value = TRUE)
    if (length(cn)) fc[[cn[1]]] else rep(NA_real_, n)
  }
  list(avg_log2FC = as.numeric(l2),
       pct.1 = if ("pct.1" %in% colnames(fc)) fc[["pct.1"]] else rep(NA_real_, n),
       pct.2 = if ("pct.2" %in% colnames(fc)) fc[["pct.2"]] else rep(NA_real_, n))
}

# --- DElegate SeuratObject v5 compatibility patch --------------------------
# DElegate's internal get_data() calls GetAssayData(object[["RNA"]],
# slot = "counts"), and the `slot` argument is DEFUNCT in SeuratObject >= 5.0
# (hard error). Surgically swap slot= -> layer= in the *current* get_data body
# (resilient to other DElegate changes) and reinject into the namespace.
# Idempotent; safe to call before every pseudoreplicate (edger/deseq/limma) run.
patch_delegate_v5 <- function() {
  if (!requireNamespace("DElegate", quietly = TRUE)) return(invisible(FALSE))
  ns <- asNamespace("DElegate")
  gd <- tryCatch(get("get_data", envir = ns), error = function(e) NULL)
  if (is.null(gd)) return(invisible(FALSE))
  b <- deparse(body(gd))
  if (!any(grepl('slot\\s*=\\s*"counts"', b))) return(invisible(FALSE))  # already ok
  b <- gsub('slot\\s*=\\s*"counts"', 'layer = "counts"', b)
  body(gd) <- parse(text = paste(b, collapse = "\n"))[[1]]
  tryCatch(assignInNamespace("get_data", gd, ns = "DElegate"),
           error = function(e) NULL)
  invisible(TRUE)
}

# --- COSG: cosine-similarity specificity markers (per-cluster) -------------
run_cosg_markers <- function(object,
                             assay = Seurat::DefaultAssay(object),
                             slot = "data",
                             mu = 1,
                             n_genes_user = 50,
                             expressed_pct = 0.1) {
  if (!requireNamespace("COSG", quietly = TRUE))
    stop("COSG package is not installed (remotes::install_github('genecell/COSGR')).")
  res <- COSG::cosg(object, groups = "all", assay = assay, slot = slot,
                    mu = mu, remove_lowly_expressed = TRUE,
                    expressed_pct = expressed_pct,
                    n_genes_user = as.integer(n_genes_user))
  clusters <- colnames(res$names)
  parts <- list()
  for (cl in clusters) {
    genes  <- as.character(res$names[[cl]])
    scores <- as.numeric(res$scores[[cl]])
    keep   <- !is.na(genes) & nzchar(genes)
    genes  <- genes[keep]; scores <- scores[keep]
    if (length(genes) == 0) next
    fc <- .marker_foldchange(object, cl, genes, assay, slot)
    # COSG has no p-value -> omit p_val / p_val_adj entirely (all-NA columns
    # are just clutter). Downstream that filters by significance (gProfiler)
    # is guarded to skip the filter when the column is absent.
    parts[[cl]] <- data.frame(
      avg_log2FC = fc$avg_log2FC,
      pct.1      = fc$pct.1,
      pct.2      = fc$pct.2,
      cluster    = cl,
      gene       = genes,
      cosg_score = scores,
      stringsAsFactors = FALSE
    )
  }
  if (!length(parts)) stop("COSG returned no markers.")
  out <- do.call(rbind, parts)
  rownames(out) <- NULL
  # provide both ranking-column names used by markers_logFCBase
  out$avg_logFC <- out$avg_log2FC * log(2)
  # keep cluster ordering / per-cluster rank by cosg_score
  out <- out[order(out$cluster, -out$cosg_score), ]
  rownames(out) <- NULL
  out
}

# --- scran::findMarkers (pairwise DE; real p-value / FDR) -------------------
run_scran_markers <- function(object,
                              assay = Seurat::DefaultAssay(object),
                              slot = "data",
                              test.type = "wilcox",
                              n_genes_user = 50) {
  if (!requireNamespace("scran", quietly = TRUE))
    stop("scran package is not installed.")
  groups <- Seurat::Idents(object)
  sce <- Seurat::as.SingleCellExperiment(object, assay = assay)
  mk <- scran::findMarkers(sce, groups = groups, test.type = test.type,
                           pval.type = "any", direction = "up",
                           assay.type = "logcounts")
  parts <- list()
  for (cl in names(mk)) {
    d <- as.data.frame(mk[[cl]])
    if (!is.null(n_genes_user) && "Top" %in% colnames(d))
      d <- d[d$Top <= as.integer(n_genes_user), , drop = FALSE]
    genes <- rownames(d)
    if (!nrow(d)) next
    # scran's effect column varies by test.type (wilcox -> AUC, t/binom ->
    # logFC). Compute real logFC + pct with FoldChange for ranking
    # compatibility; keep scran's real p.value / FDR.
    fc <- .marker_foldchange(object, cl, genes, assay, slot)
    parts[[cl]] <- data.frame(
      p_val      = d$p.value,
      avg_log2FC = fc$avg_log2FC,
      pct.1      = fc$pct.1,
      pct.2      = fc$pct.2,
      p_val_adj  = d$FDR,
      cluster    = cl,
      gene       = genes,
      stringsAsFactors = FALSE
    )
  }
  if (!length(parts)) stop("scran::findMarkers returned no markers.")
  out <- do.call(rbind, parts)
  rownames(out) <- NULL
  out$avg_logFC <- out$avg_log2FC * log(2)
  out
}
