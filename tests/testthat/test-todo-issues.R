local_content <- function(files) {
  root <- withr::local_tempdir(.local_envir = parent.frame())
  for (path in names(files)) {
    dir.create(
      file.path(root, dirname(path)),
      recursive = TRUE,
      showWarnings = FALSE
    )
    writeLines(files[[path]], file.path(root, path))
  }
  root
}

describe("todo_scan()", {
  it("finds TODO and FIXME markers with their text and line", {
    root <- local_content(list(
      "content/a.md" = c(
        "# Title",
        "",
        "TODO: write the intro",
        "FIXME broken link"
      ),
      "content/sub/b.qmd" = c("<!-- TODO: add alt text -->", "fine")
    ))
    found <- todo_scan(root)
    expect_equal(
      found$path,
      c("content/a.md", "content/a.md", "content/sub/b.qmd")
    )
    expect_equal(found$line, c(3L, 4L, 1L))
    expect_equal(found$marker, c("TODO", "FIXME", "TODO"))
    expect_equal(
      found$text,
      c("write the intro", "broken link", "add alt text")
    )
  })

  it("ignores files outside the scanned paths and extensions", {
    root <- local_content(list(
      "content/a.md" = "TODO: keep",
      "content/script.R" = "# TODO: skip",
      "layouts/x.md" = "TODO: skip"
    ))
    expect_equal(todo_scan(root)$text, "keep")
  })

  it("does not match marker words inside other words", {
    root <- local_content(list("content/a.md" = "The TODOS list and mastodon"))
    expect_equal(nrow(todo_scan(root)), 0)
  })

  it("returns an empty frame when nothing matches or the path is missing", {
    root <- local_content(list("content/a.md" = "clean"))
    expect_equal(nrow(todo_scan(root)), 0)
    expect_equal(nrow(todo_scan(root, paths = "nope")), 0)
    expect_named(todo_scan(root), c("path", "line", "marker", "text", "key"))
  })

  it("keys a marker by path and text, not by line", {
    root <- local_content(list("content/a.md" = c("", "TODO: same")))
    moved <- local_content(list("content/a.md" = c("", "", "", "TODO: same")))
    expect_equal(todo_scan(root)$key, todo_scan(moved)$key)
    expect_match(todo_scan(root)$key, "^[0-9a-f]{12}$")
  })
})

describe("todo_issue_title()", {
  it("truncates long text and falls back to the file name", {
    long <- strrep("x", 80)
    titles <- todo_issue_title(
      c("TODO", "FIXME"),
      c(long, ""),
      c("content/a.md", "content/b.md")
    )
    expect_equal(nchar(titles[1]), nchar("TODO: ") + 70)
    expect_equal(titles[2], "FIXME in b.md")
  })
})

describe("todo_sync()", {
  local_gh <- function(open_issues, .env = parent.frame()) {
    calls <- list()
    local_mocked_bindings(
      gh = function(endpoint, ...) {
        calls[[length(calls) + 1]] <<- c(list(endpoint = endpoint), list(...))
        if (startsWith(endpoint, "GET")) {
          return(open_issues)
        }
        list(number = 42L)
      },
      .package = "gh",
      .env = .env
    )
    function() calls
  }

  it("opens an issue for a new marker, with a permalink and hidden key", {
    root <- local_content(list("content/a.md" = "TODO: write it"))
    calls <- local_gh(list())
    expect_message(
      result <- todo_sync("rladies", "guide", root = root, ref = "abc1234def"),
      "1 opened, 0 closed"
    )
    post <- calls()[[2]]
    expect_equal(post$endpoint, "POST /repos/{owner}/{repo}/issues")
    expect_equal(post$title, "TODO: write it")
    expect_equal(post$labels, list("todo"))
    expect_match(post$body, "blob/abc1234def/content/a.md#L1", fixed = TRUE)
    expect_match(
      post$body,
      paste0("<!-- jinx-todo: ", todo_scan(root)$key, " -->"),
      fixed = TRUE
    )
    expect_equal(result$created, 42L)
  })

  it("leaves a marker alone when its issue is already open", {
    root <- local_content(list("content/a.md" = "TODO: write it"))
    key <- todo_scan(root)$key
    calls <- local_gh(list(
      list(number = 7L, body = paste0("x\n<!-- jinx-todo: ", key, " -->"))
    ))
    expect_message(
      result <- todo_sync("rladies", "guide", root = root),
      "0 opened, 0 closed"
    )
    expect_length(calls(), 1)
    expect_length(result$created, 0)
  })

  it("closes an issue whose marker is gone and ignores pull requests", {
    root <- local_content(list("content/a.md" = "clean"))
    calls <- local_gh(list(
      list(number = 7L, body = "<!-- jinx-todo: 0123456789ab -->"),
      list(
        number = 8L,
        body = "<!-- jinx-todo: ba9876543210 -->",
        pull_request = list()
      ),
      list(number = 9L, body = "a human issue")
    ))
    expect_message(
      result <- todo_sync("rladies", "guide", root = root, ref = "abc1234def"),
      "0 opened, 1 closed"
    )
    endpoints <- vapply(calls(), `[[`, character(1), "endpoint")
    expect_equal(
      endpoints[-1],
      c(
        "POST /repos/{owner}/{repo}/issues/{issue_number}/comments",
        "PATCH /repos/{owner}/{repo}/issues/{issue_number}"
      )
    )
    expect_equal(calls()[[3]]$issue_number, 7L)
    expect_equal(calls()[[3]]$state, "closed")
    expect_match(calls()[[2]]$body, "abc1234", fixed = TRUE)
    expect_equal(result$closed, 7L)
  })

  it("fails instead of reopening everything when issues cannot be read", {
    root <- local_content(list("content/a.md" = "TODO: write it"))
    local_mocked_bindings(
      gh = function(endpoint, ...) stop("boom"),
      .package = "gh"
    )
    expect_error(todo_sync("rladies", "guide", root = root), "boom")
  })
})
