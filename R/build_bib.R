# build_bib.R
#
# Reads all GitHub issues labelled "publication: approved", resolves the DOIs
# that publications.bib does not hold yet via CrossRef, and appends them.
# Entries already in the file are never rewritten, so hand edits stay as they
# are and each run only looks up what is new.
#
# Run: Rscript R/build_bib.R
# Requires: GITHUB_TOKEN in environment

library(RefManageR)
library(gh)
library(glue)

`%||%` <- function(a, b) if (!is.null(a) && length(a) > 0 && !is.na(a[1])) a else b

# ── Config ────────────────────────────────────────────────────────────────────

# GitHub Actions sets GITHUB_REPOSITORY to "owner/repo", so the script follows
# the repository if it moves. The fallback serves runs outside Actions.
slug  <- strsplit(
  Sys.getenv("GITHUB_REPOSITORY", "gkaramanis/papadopoulos-lab.github.io"),
  "/", fixed = TRUE
)[[1]]
OWNER <- slug[1]
REPO  <- slug[2]
LABEL  <- "publication: approved"
OUTFILE <- "publications.bib"

# ── Read approved issues ──────────────────────────────────────────────────────

message("Reading approved issues from GitHub...")
issues <- tryCatch(
  gh::gh(
    "GET /repos/{owner}/{repo}/issues",
    owner    = OWNER,
    repo     = REPO,
    labels   = LABEL,
    state    = "all",
    per_page = 100,
    .limit   = Inf
  ),
  error = function(e) stop(glue("Could not read issues: {e$message}"))
)
message(glue("Found {length(issues)} approved issues."))

# ── Extract DOIs ──────────────────────────────────────────────────────────────

dois <- vapply(issues, function(i) {
  body <- i$body %||% ""
  m <- regmatches(body, regexpr("(?<=<!-- doi: )[^\\s]+(?= -->)", body, perl = TRUE))
  if (length(m) == 0) NA_character_ else m
}, character(1))

normalize_doi <- function(doi) {
  tolower(sub("^https?://(dx\\.)?doi\\.org/", "", trimws(doi)))
}

dois <- unique(normalize_doi(dois[!is.na(dois)]))

if (length(dois) == 0) {
  message("No approved issues found — publications.bib not updated.")
  quit(status = 0)
}

# ── Read existing publications.bib ────────────────────────────────────────────

extract_doi_from_entry <- function(e) {
  doi <- tryCatch(as.character(e$doi), error = function(x) NA_character_)
  if (is.null(doi) || length(doi) == 0) return(NA_character_)
  normalize_doi(doi)
}

# Some hand-added entries carry no DOI field, so titles are compared too.
extract_title_from_entry <- function(e) {
  ti <- tryCatch(as.character(e$title), error = function(x) NA_character_)
  if (is.null(ti) || length(ti) == 0) return(NA_character_)
  ti <- tolower(trimws(ti))
  gsub("[^a-z0-9]+", " ", ti)
}

seen_doi   <- character(0)
seen_title <- character(0)
seen_key   <- character(0)

if (file.exists(OUTFILE) && file.size(OUTFILE) > 0) {
  # A file that cannot be read stops the run. Appending to it blind would
  # duplicate every entry.
  existing <- tryCatch(
    RefManageR::ReadBib(OUTFILE, check = FALSE),
    error = function(e) stop(glue("Could not read existing {OUTFILE}: {e$message}"))
  )
  idx        <- seq_along(existing)
  seen_doi   <- vapply(idx, function(i) extract_doi_from_entry(existing[i]), character(1))
  seen_title <- vapply(idx, function(i) extract_title_from_entry(existing[i]), character(1))
  seen_key   <- names(existing)
  message(glue("{length(existing)} entries already in {OUTFILE}."))
}

# ── Resolve the DOIs that are not in the file yet ─────────────────────────────

dois <- setdiff(dois, seen_doi)

if (length(dois) == 0) {
  message("Every approved DOI is already in publications.bib. Nothing to add.")
  quit(status = 0)
}

message(glue("Resolving {length(dois)} new DOI(s) via CrossRef..."))

entries <- list()
failed  <- character(0)

for (doi in dois) {
  bib <- tryCatch({
    message(glue("  {doi}"))
    RefManageR::GetBibEntryWithDOI(doi)
  }, error = function(e) {
    message(glue("  ✗ Could not resolve: {e$message}"))
    NULL
  })

  if (is.null(bib) || length(bib) == 0) {
    failed <- c(failed, doi)
  } else {
    d <- extract_doi_from_entry(bib)
    t <- extract_title_from_entry(bib)
    has_d <- !is.na(d) && nzchar(d)
    has_t <- !is.na(t) && nzchar(t)

    # The same paper can sit under a second DOI (a preprint, say), or in the
    # file without a DOI field, so the title is checked as well.
    if ((has_d && d %in% seen_doi) || (has_t && t %in% seen_title)) {
      message("    already in the file under another DOI or by title, skipped")
    } else {
      # Keys must stay unique across the whole file
      key <- make.unique(c(seen_key, names(bib)), sep = "_")
      names(bib) <- key[length(key)]

      # Append the BibEntry itself. Using c(entries, bib) would strip its
      # class and splice its fields into the list, which then breaks WriteBib.
      entries[[length(entries) + 1]] <- bib

      seen_key <- key
      if (has_d) seen_doi   <- c(seen_doi, d)
      if (has_t) seen_title <- c(seen_title, t)
    }
  }

  Sys.sleep(0.5)
}

# ── Report failures ───────────────────────────────────────────────────────────

if (length(failed) > 0) {
  message(glue("\n{length(failed)} DOI(s) could not be resolved:"))
  for (d in failed) message(glue("  - {d}"))
  message("Add these manually to publications.bib if needed.")
}

# ── Append the new entries ────────────────────────────────────────────────────

if (length(entries) == 0) {
  message("No new entries to add. publications.bib not changed.")
  quit(status = 0)
}

new_bib <- do.call(c, entries)

if (!inherits(new_bib, "BibEntry")) {
  stop("Resolved entries did not combine into a BibEntry; got class ",
       paste(class(new_bib), collapse = "/"))
}

tmp <- tempfile(fileext = ".bib")
RefManageR::WriteBib(new_bib, file = tmp, verbose = FALSE)
new_text <- readLines(tmp, encoding = "UTF-8")

# CrossRef sends apostrophes as {\textquoteright}, which the site's bib reader
# cannot parse. It cuts the name off there, so O'Brien prints as O.
new_text <- gsub("{\\textquoteright}", "'", new_text, fixed = TRUE)

con <- file(OUTFILE, open = "a", encoding = "UTF-8")
writeLines(c("", new_text), con)
close(con)
message(glue("\nAppended {length(new_bib)} entries to {OUTFILE}."))
