#' Find TODO and FIXME markers in a repository's content
#'
#' Scans text files for lines carrying a marker word such as `TODO:` and
#' returns one row per marker. Each row gets a `key` derived from the file
#' path and the marker text, so a marker keeps its identity when lines move
#' around it and gets a new one when its wording changes.
#'
#' @param root Directory the repository is checked out in.
#' @param paths Subdirectories of `root` to scan.
#' @param markers Marker words, matched as whole words.
#' @param extensions File extensions to scan.
#'
#' @return A data frame with `path` (relative to `root`), `line`, `marker`,
#'   `text` and `key`.
#'
#' @examples
#' \dontrun{
#' todo_scan(".", paths = "content")
#' }
#' @family todo-issues
#' @export
todo_scan <- function(
  root = ".",
  paths = "content",
  markers = c("TODO", "FIXME"),
  extensions = c("md", "qmd", "Rmd", "yml", "yaml")
) {
  ext_pattern <- paste0("\\.(", paste(extensions, collapse = "|"), ")$")
  files <- unlist(lapply(paths, function(p) {
    file.path(
      p,
      list.files(file.path(root, p), ext_pattern, recursive = TRUE)
    )
  }))
  pattern <- paste0("\\b(", paste(markers, collapse = "|"), ")\\b:?\\s*(.*)$")
  found <- lapply(files, todo_scan_file, root = root, pattern = pattern)
  out <- do.call(rbind, c(list(todo_empty()), found))
  out$key <- todo_key(out$path, out$text)
  out
}

todo_scan_file <- function(path, root, pattern) {
  lines <- readLines(file.path(root, path), warn = FALSE, encoding = "UTF-8")
  hits <- grep(pattern, lines, perl = TRUE)
  if (!length(hits)) {
    return(todo_empty())
  }
  parts <- regmatches(lines[hits], regexec(pattern, lines[hits], perl = TRUE))
  text <- vapply(parts, `[`, character(1), 3)
  data.frame(
    path = rep(path, length(hits)),
    line = hits,
    marker = vapply(parts, `[`, character(1), 2),
    text = trimws(sub("\\s*-->\\s*$", "", text)),
    stringsAsFactors = FALSE
  )
}

todo_empty <- function() {
  data.frame(
    path = character(0),
    line = integer(0),
    marker = character(0),
    text = character(0),
    stringsAsFactors = FALSE
  )
}

todo_key <- function(path, text) {
  substr(
    as.character(openssl::sha1(paste0(path, "\n", text, recycle0 = TRUE))),
    1,
    12
  )
}

todo_marker_pattern <- function() {
  "<!-- jinx-todo: ([0-9a-f]{12}) -->"
}

#' Open an issue for every content TODO and close the ones that are gone
#'
#' Compares the markers [todo_scan()] finds against the repository's open
#' issues. Every marker without an issue gets one, labelled and linking to
#' the line; every jinx-opened issue whose marker has disappeared from the
#' content is closed with a comment. Issues are matched by a hidden key in
#' their body, so editing the issue's title or labels does not break the
#' link.
#'
#' @inheritParams todo_scan
#' @param owner,repo The GitHub repository.
#' @param ref The commit the content was scanned at, used for permalinks.
#' @param label Label put on each issue jinx opens.
#'
#' @return Invisibly, a list with the `created` and `closed` issue numbers.
#'
#' @examples
#' \dontrun{
#' todo_sync("rladies", "rladiesguide", ref = Sys.getenv("GITHUB_SHA"))
#' }
#' @family todo-issues
#' @export
todo_sync <- function(
  owner,
  repo,
  root = ".",
  paths = "content",
  ref = "main",
  label = "todo",
  markers = c("TODO", "FIXME"),
  extensions = c("md", "qmd", "Rmd", "yml", "yaml")
) {
  todos <- todo_scan(root, paths, markers, extensions)
  open <- todo_open_issues(owner, repo)
  new <- todos[!todos$key %in% open$key, , drop = FALSE]
  gone <- open$number[!open$key %in% todos$key]

  created <- unlist(Map(
    function(title, body) {
      gh::gh(
        "POST /repos/{owner}/{repo}/issues",
        owner = owner,
        repo = repo,
        title = title,
        body = body,
        labels = list(label)
      )$number
    },
    todo_issue_title(new$marker, new$text, new$path),
    todo_issue_body(new, owner, repo, ref)
  ))
  closed <- unlist(lapply(
    gone,
    todo_issue_close,
    owner = owner,
    repo = repo,
    ref = ref
  ))

  cli::cli_alert_success(
    "TODO issues: {length(created)} opened, {length(closed)} closed, ",
    "{nrow(todos)} in content"
  )
  invisible(list(created = as.integer(created), closed = as.integer(closed)))
}

todo_open_issues <- function(owner, repo) {
  issues <- gh::gh(
    "GET /repos/{owner}/{repo}/issues",
    owner = owner,
    repo = repo,
    state = "open",
    per_page = 100,
    .limit = Inf
  )
  issues <- Filter(function(x) is.null(x$pull_request), issues)
  bodies <- vapply(issues, function(x) x$body %||% "", character(1))
  keys <- regmatches(bodies, regexec(todo_marker_pattern(), bodies))
  keys <- vapply(
    keys,
    function(m) if (length(m)) m[2] else NA_character_,
    character(1)
  )
  data.frame(
    number = vapply(issues, function(x) as.integer(x$number), integer(1))[
      !is.na(keys)
    ],
    key = keys[!is.na(keys)],
    stringsAsFactors = FALSE
  )
}

todo_issue_title <- function(marker, text, path) {
  short <- ifelse(nchar(text) > 70, paste0(strtrim(text, 67), "..."), text)
  ifelse(
    nzchar(short),
    paste0(marker, ": ", short),
    paste0(marker, " in ", basename(path))
  )
}

todo_issue_body <- function(todos, owner, repo, ref) {
  url <- paste0(
    "https://github.com/",
    owner,
    "/",
    repo,
    "/blob/",
    ref,
    "/",
    todos$path,
    "#L",
    todos$line
  )
  paste0(
    "> ",
    todos$marker,
    ": ",
    todos$text,
    "\n\n",
    "[`",
    todos$path,
    "` line ",
    todos$line,
    "](",
    url,
    ")\n\n",
    "Opened by jinx from a `",
    todos$marker,
    "` marker in the content. ",
    "Remove the marker and jinx closes this issue on the next push.\n\n",
    "<!-- jinx-todo: ",
    todos$key,
    " -->",
    recycle0 = TRUE
  )
}

todo_issue_close <- function(number, owner, repo, ref) {
  gh::gh(
    "POST /repos/{owner}/{repo}/issues/{issue_number}/comments",
    owner = owner,
    repo = repo,
    issue_number = number,
    body = glue::glue(
      "The marker this issue tracked is no longer in the content as of ",
      "`{substr(ref, 1, 7)}`, so jinx is closing it."
    )
  )
  gh::gh(
    "PATCH /repos/{owner}/{repo}/issues/{issue_number}",
    owner = owner,
    repo = repo,
    issue_number = number,
    state = "closed",
    state_reason = "completed"
  )
  number
}
