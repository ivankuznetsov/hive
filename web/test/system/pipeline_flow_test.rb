require "application_system_test_case"
require "hive/task_workspace/builder"

# Browser-level happy path over the real pipeline: sign in (dev seam), see
# the grid, compose an idea with an attached image (upload button path),
# watch the new task arrive over Turbo Streams WITHOUT a reload, approve it
# through a gate. Page-object style: interactions go through the helpers
# below, not raw selectors in test bodies.
class PipelineFlowTest < ApplicationSystemTestCase
  setup do
    @project = create_hive_project!
    configure_owner!
  end

  teardown do
    StatusBroadcaster.stop!
  end

  # --- page object helpers -------------------------------------------------

  def compose_idea(text)
    fill_in "New idea", with: text
    # Explicit project choice: individual examples may register multiple
    # projects, so the single-project preselect cannot always be relied on.
    find(".composer select[name='project']").find("option[value='#{@project}']").select_option
  end

  def attach_composer_image(path)
    # The picker input is visually hidden by design; Capybara must still
    # drive the real element (make_visible only unhides, the change event
    # and Stimulus pipeline run exactly as for a user).
    attach_file path do
      find("button[aria-label='Attach image']").click
    end
  end

  def submit_idea
    click_button "Add idea"
  end

  def move_to_brainstorm(slug)
    source = stage_dir(@project, "1-inbox").join(slug)
    destination = stage_dir(@project, "2-brainstorm").join(slug)
    destination.dirname.mkpath
    FileUtils.mv(source, destination)
    refresh_status_feed!
    destination
  end

  # --- tests ---------------------------------------------------------------

  test "mobile status keeps composer controls inside the viewport" do
    create_hive_project!("topgreendeals.co.uk")
    create_hive_project!("architecture")
    sign_in!
    page.current_window.resize_to(390, 844)
    visit "/"

    metrics = page.evaluate_script(<<~JS)
      (() => {
        const viewportWidth = document.documentElement.clientWidth
        const selectors = [
          ".composer",
          ".composer select[name='project']",
          ".composer-attach",
          ".composer input[type='submit']",
          ".daemon-panel"
        ]
        return {
          pageWidth: document.documentElement.scrollWidth,
          viewportWidth,
          controls: selectors.map((selector) => {
            const rect = document.querySelector(selector).getBoundingClientRect()
            return { selector, left: rect.left, right: rect.right }
          })
        }
      })()
    JS

    assert_equal metrics.fetch("viewportWidth"), metrics.fetch("pageWidth"),
                 "the status page must not overflow the mobile viewport"
    metrics.fetch("controls").each do |control|
      assert_operator control.fetch("left"), :>=, 0, "#{control.fetch('selector')} starts off-screen"
      assert_operator control.fetch("right"), :<=, metrics.fetch("viewportWidth"),
                      "#{control.fetch('selector')} ends off-screen"
    end
  end

  test "login gate, composer with image, live stream update, safe task controls" do
    # Unauthenticated → login page, nothing leaks.
    visit "/"
    assert_selector "h1", text: "Hive web", wait: 5
    assert_button "Continue with GitHub"
    assert_no_selector ".task-row", wait: 0

    sign_in!
    visit grid_path

    # Composer: attach an image via the upload button; the placeholder must
    # appear in the text and a removable chip must render.
    compose_idea "Browser test idea"
    attach_composer_image fixture_image
    assert_field "New idea", with: /\[image1\]/,
                 wait: 5
    assert_selector ".chip", text: "image1", count: 1

    # Reproduce the filesystem broadcaster winning the race against the POST:
    # a page-wide refresh at submit-start must not abort the originating form.
    # Other clients remain eligible for the refresh.
    page.execute_script <<~JS
      document.addEventListener("turbo:submit-start", () => {
        const stream = document.createElement("turbo-stream")
        stream.setAttribute("action", "refresh")
        document.documentElement.appendChild(stream)
      }, { once: true })
    JS
    submit_idea
    assert_selector ".flash-notice", text: "Idea added", wait: 5
    assert page.has_field?("New idea", with: "", wait: 5),
           "a submitted permanent composer must not retain a duplicate-ready draft"
    assert_no_selector ".chip", wait: 0
    assert_equal 0, page.evaluate_script("document.querySelector('[data-composer-target=\"files\"]').files.length"),
                 "successful submission must release the staged upload transport"
    assert_equal @project, find(".composer select[name='project']").value,
                 "clearing the completed draft should retain the operator's project context"

    # The task folder + asset must exist on disk (real Commands::New ran).
    folder = stage_dir(@project, "1-inbox").children
                                           .find { |c| c.basename.to_s.start_with?("browser-test-idea") }
    assert folder, "the composed idea must become a 1-inbox task"
    assert folder.join("assets", "image1.png").file?, "the attached image must land in assets/"

    # Live update: a task created OUTSIDE the browser (CLI path) must appear
    # in the open grid via Turbo Streams — no reload, no polling JS.
    row_count_before = all(".task-row").size
    wait_for_live_status
    create_task!(@project, "Streamed from the CLI")
    assert_selector ".task-row", text: /streamed from the cli/i, wait: 10
    assert_operator all(".task-row").size, :>, row_count_before,
                    "the new row must arrive over the stream, not a reload"

    # Canonical task creation publishes exact zero-history evidence, so the
    # confirm-gated force route is available without a repair round trip.
    task_href = "/tasks/#{@project}/#{folder.basename}"
    assert_selector ".task-row a[href='#{task_href}']", text: "Browser test idea", wait: 5
    visit task_href
    assert_selector "h1", text: "Browser test idea", wait: 5
    wait_for_live_status
    # The state machine drives the buttons: an unmarked stage offers no
    # doomed Approve as a headline action — the Force override lives in the
    # Advanced section at the bottom, confirm-gated.
    assert_no_button "Approve", exact: true, wait: 0
    find(".advanced summary").click
    within(".advanced") { assert_button "Force approve", disabled: false }
    assert folder.directory?, "an untouched control must leave the inbox task in place"
  end

  test "plan review detail offers an exact decision but no force bypass" do
    slug = create_task!(@project, "Review decision probe")
    source = stage_dir(@project, "1-inbox").join(slug)
    destination = stage_dir(@project, "3-plan").join(slug)
    destination.dirname.mkpath
    FileUtils.mv(source, destination)
    long_plan = (1..10).map { |n| "## Section #{n}\n\n#{'An ordinary, long plan paragraph. ' * 40}\n\n" }.join
    destination.join("plan.md").write("# Plan\n\n#{long_plan}<!-- WAITING -->\n")

    details = system_plan_review_details
    with_replaced_task_method(:plan_review_details, -> { details }) do
      sign_in!
      visit "/tasks/#{@project}/#{slug}"

      assert_selector "section.plan-review[data-review-state='awaiting_decision']", wait: 5
      within "section.plan-review" do
        assert_text "mandatory"
        assert_text "Choose the rollback boundary"
        assert_field "Answer this finding"
        assert_button "Record answer"
        assert_selector "input[name=expected_artifact_digest][value='#{'e' * 64}']",
                        visible: :all
      end
      # The bound decision is the page's action: it precedes the long plan
      # and is reachable in the first viewport, without scrolling the plan.
      positions = page.evaluate_script(<<~JS)
        (() => {
          const action = [...document.querySelectorAll("section.plan-review input[type=submit], section.plan-review button")]
            .find(el => (el.value || el.textContent).trim() === "Record answer")
          const plan = document.querySelector("#workspace-primary-result")
          return { action: action.getBoundingClientRect().top + scrollY, plan: plan.getBoundingClientRect().top + scrollY,
                   critique: document.querySelector("#plan-review-title").getBoundingClientRect().top, viewport: innerHeight,
                   order: action.compareDocumentPosition(plan) & Node.DOCUMENT_POSITION_FOLLOWING }
        })()
      JS
      assert_operator positions.fetch("action"), :<, positions.fetch("plan")
      assert_operator positions.fetch("order"), :>, 0
      assert_operator positions.fetch("critique"), :<, positions.fetch("viewport"),
                      "the critique heading must be visible without scrolling past the plan"
      assert_selector "section.plan-review", count: 1
      find(".advanced summary").click
      assert_no_button "Force approve", wait: 0
    end
  end

  test "a failed Turbo submission keeps the draft and staged attachment" do
    sign_in!
    compose_idea "Keep this failed draft"
    attach_composer_image fixture_image
    assert_selector ".chip", text: "image1", count: 1

    execute_script(<<~JS)
      document.querySelector("#composer").dispatchEvent(new CustomEvent("turbo:submit-end", {
        bubbles: true,
        detail: { success: false, fetchResponse: { statusCode: 422 } }
      }))
    JS

    assert_equal "Keep this failed draft [image1]", find("textarea[aria-label='New idea']").value
    assert_selector ".chip", text: "image1", count: 1
    assert_equal 1, page.evaluate_script(
      "document.querySelector('[data-composer-target=files]').files.length"
    ), "a 422 must leave the upload transport retryable"
  end

  test "composer bounds a batch to the server image limits" do
    sign_in!
    compose_idea "Bound this upload batch"
    composer = find("#composer", visible: :all)
    assert_equal IdeasController::MAX_IMAGES.to_s, composer["data-composer-max-files-value"]
    assert_equal IdeasController::MAX_IMAGE_BYTES.to_s, composer["data-composer-max-file-bytes-value"]

    pick_composer_files(Array.new(9, 1) + [ IdeasController::MAX_IMAGE_BYTES + 1 ])

    assert_selector ".chip", count: IdeasController::MAX_IMAGES
    assert_no_selector ".chip img", wait: 0
    assert_no_selector ".chip", text: "image9", wait: 0
    assert_selector ".composer-feedback[role='status'][aria-atomic='true']:not([hidden])"
    assert_text "1 image exceeded the 10 MB limit"
    assert_text "Only 8 images can be attached; 1 image not added"
    assert_equal IdeasController::MAX_IMAGES, page.evaluate_script(
      "document.querySelector('[data-composer-target=files]').files.length"
    )
    assert_equal (1..IdeasController::MAX_IMAGES).map { |index| "image#{index}.png" },
                 page.evaluate_script(
                   "Array.from(document.querySelector('[data-composer-target=files]').files, file => file.name)"
                 )
    assert_equal (1..IdeasController::MAX_IMAGES).map { |index| "[image#{index}]" },
                 find("textarea[aria-label='New idea']").value.scan(/\[image\d+\]/)

    execute_script(<<~JS)
      const controller = window.Stimulus.getControllerForElementAndIdentifier(
        document.querySelector("#composer"), "composer"
      )
      window.testBatchInspections = 0
      const enormousBatch = new Proxy({ length: 1_000_000 }, {
        get(target, property) {
          if (typeof property === "string" && /^\d+$/.test(property)) {
            window.testBatchInspections += 1
            return new File(["x"], `${property}.png`, { type: "image/png" })
          }
          return Reflect.get(target, property)
        }
      })
      controller.addFiles(enormousBatch)
    JS
    assert_operator page.evaluate_script("window.testBatchInspections"), :<=, 16
    assert_text "Additional files were not inspected"
    assert_equal IdeasController::MAX_IMAGES, page.evaluate_script(
      "document.querySelector('[data-composer-target=files]').files.length"
    )
  end

  test "a successful response clears the permanent composer before Turbo renders" do
    sign_in!
    compose_idea "Clear this completed draft"
    attach_composer_image fixture_image
    assert_selector ".chip", text: "image1", count: 1

    execute_script(<<~JS)
      document.querySelector("#composer").dispatchEvent(new CustomEvent("turbo:before-fetch-response", {
        bubbles: true,
        detail: { fetchResponse: { succeeded: true } }
      }))
    JS

    assert_equal "", find("textarea[aria-label='New idea']").value
    assert_no_selector ".chip", wait: 0
    assert_equal 0, page.evaluate_script(
      "document.querySelector('[data-composer-target=files]').files.length"
    ), "a successful response must release the upload before a permanent-node reconnect"
    assert_equal @project, find(".composer select[name='project']").value
  end

  test "composer reconnect rebuilds staged attachments before adding another" do
    sign_in!
    compose_idea "Reconnect attachments"
    attach_composer_image fixture_image
    assert_selector ".chip", text: "image1", count: 1

    # Move the exact permanent form out and back across animation frames. This
    # drives a real Stimulus disconnect/connect while preserving the browser's
    # FileList, matching Turbo moving a permanent node into a morphed document.
    execute_script(<<~JS)
      const form = document.querySelector("#composer")
      const marker = document.createComment("composer reconnect marker")
      form.before(marker)
      form.remove()
      requestAnimationFrame(() => {
        marker.after(form)
        requestAnimationFrame(() => {
          form.dataset.testReconnected = "true"
          setTimeout(() => { document.body.dataset.attachmentCleanupSettled = "true" }, 150)
        })
      })
    JS
    assert_selector "#composer[data-test-reconnected='true']", wait: 5
    assert_selector "body[data-attachment-cleanup-settled='true']", visible: :all, wait: 5
    assert_equal 1, page.evaluate_script(
      "document.querySelector('[data-composer-target=files]').files.length"
    ), "a Turbo-permanent move must cancel deferred attachment cleanup"

    attach_composer_image fixture_image

    assert_selector ".chip", text: "image1", count: 1
    assert_selector ".chip", text: "image2", count: 1
    names = page.evaluate_script(
      "Array.from(document.querySelector('[data-composer-target=files]').files).map(file => file.name)"
    )
    assert_equal %w[image1.png image2.png], names,
                 "reconnect must restore image1 before image2 rebuilds the transport"

    submit_idea
    assert_selector ".flash-notice", text: "Idea added", wait: 5
    folder = stage_dir(@project, "1-inbox").children
                                           .find { |child| child.basename.to_s.start_with?("reconnect-attachments") }
    assert folder.join("assets", "image1.png").file?
    assert folder.join("assets", "image2.png").file?
  end

  test "composer releases staged files after a true disconnect" do
    sign_in!
    compose_idea "Release this staged file"
    attach_composer_image fixture_image
    assert_selector ".chip", text: "image1", count: 1

    execute_script(<<~JS)
      const controller = window.Stimulus.getControllerForElementAndIdentifier(
        document.querySelector("#composer"), "composer"
      )
      document.querySelector("#composer").remove()
      setTimeout(() => {
        document.body.dataset.detachedAttachmentCount = String(controller.attachments.size)
        document.body.dataset.detachedFileCount = String(controller.filesTarget.files.length)
      }, 150)
    JS

    assert_selector "body[data-detached-attachment-count='0'][data-detached-file-count='0']",
                    visible: :all, wait: 5
  end

  test "an ownerless Hive web instance offers the claim flow, not config-editing homework" do
    # No web config at all: the shipped client_id default makes the instance
    # immediately claimable — the first sign-in becomes the owner.
    path = File.join(ENV["HIVE_HOME"], "config.yml")
    data = YAML.safe_load_file(path) || {}
    data.delete("web")
    File.write(path, data.to_yaml)

    visit "/login"

    assert_text "first GitHub sign-in becomes its owner"
    assert_button "Continue with GitHub"
  end

  test "the project rail filters the grid and survives live updates" do
    # A JSON-looking name proves Stimulus does not type-coerce the identifier.
    filtered = create_hive_project!("123")
    active = create_hive_project!("rail-active-app")
    create_task!(filtered, "Filter task one")
    create_task!(active, "Active task one")
    sign_in!
    visit grid_path
    assert_selector ".project-section[data-project-name='#{filtered}']"
    assert_selector ".project-section[data-project-name='#{active}']"

    fill_in "New idea", with: "Filter navigation draft"
    attach_composer_image fixture_image
    find(".composer select[name='project']").find("option[value='#{active}']").select_option

    # Opening a project in another tab must not retarget this tab's unfinished
    # composer. Prevent the synthetic link's default action after Stimulus sees
    # the real modified click.
    execute_script(<<~JS, filtered)
      const name = arguments[0]
      const link = Array.from(document.querySelectorAll(".project-nav a:not(.project-nav-add)"))
        .find((candidate) => candidate.dataset.projectFilterNameParam === name)
      document.addEventListener("click", (event) => event.preventDefault(), { once: true })
      link.dispatchEvent(new MouseEvent("click", {
        bubbles: true, cancelable: true, button: 0, ctrlKey: true
      }))
    JS
    assert_current_path grid_path
    assert_equal active, composer_project,
                 "a modified link click must not retarget the current tab's composer"

    click_project_filter(filtered)
    assert_selector ".project-section[data-project-name='#{filtered}']"
    assert_no_selector ".project-section[data-project-name='#{active}']",
                       wait: 5
    assert_includes page.current_url, "project=#{filtered}",
                    "the choice must reach the URL so reloads land filtered"
    assert_equal filtered, composer_project,
                 "filtering is a context switch — new ideas should land in that project"
    assert_equal "Filter navigation draft [image1]", find("textarea[aria-label='New idea']").value
    assert_selector ".chip", text: "image1", count: 1
    assert_equal [ "image1.png" ], page.evaluate_script(
      "Array.from(document.querySelector('[data-composer-target=files]').files, file => file.name)"
    ), "the real staged FileList must survive the Turbo project navigation"

    # The broadcast refreshes the current filtered URL, so unrelated project
    # markup never enters the document.
    wait_for_live_status
    create_task!(active, "Active task two")
    assert_selector ".project-nav a[data-project-filter-name-param='#{active}'] ~ " \
                    "a[data-project-filter-name-param='#{filtered}']",
                    wait: 10
    assert_no_selector ".project-section[data-project-name='#{active}']", visible: :all, wait: 5
    assert_no_selector ".task-row", text: "Active task two", visible: :all, wait: 5
    assert_selector ".task-row", text: "Filter task one",
                    count: 1
    rail_projects = page.evaluate_script(
      "Array.from(document.querySelectorAll('.project-nav a:not(.project-nav-add)'), node => node.textContent.trim())"
    )
    assert_operator rail_projects.index(active), :<, rail_projects.index(filtered),
                    "the rail must adopt the live activity order"
    composer_projects = page.evaluate_script(
      "Array.from(document.querySelectorAll(\".composer select[name='project'] option:not([disabled])\"), " \
      "node => node.value)"
    )
    assert_operator composer_projects.index(active), :<, composer_projects.index(filtered),
                    "the permanent composer must adopt the live activity order"
    assert_equal filtered, composer_project,
                 "reordering projects must preserve the operator's selection"

    click_project_filter(nil)
    assert_selector ".project-section[data-project-name='#{active}']"
    assert_selector ".task-row", text: "Active task two"
    assert_equal filtered, composer_project,
                 "widening the view must not discard the composer's project choice"

    execute_script <<~JS
      document.addEventListener("turbo:load", () => {
        document.documentElement.dataset.projectRailSubmitted = "true"
      }, { once: true })
    JS
    submit_idea
    assert_field "New idea", with: "", wait: 5
    assert_selector "html[data-project-rail-submitted='true']", wait: 10
    # The broadcaster owns the next status scan; wait for that live update
    # before synthesizing its refresh stream. A redirect GET intentionally
    # reads the last completed snapshot rather than scanning the fleet.
    assert_selector ".task-row", text: "Filter navigation draft", count: 1, wait: 10

    # A live refresh after the redirect consumes the one-request Rails flash.
    # Exercise that ordering after the submitted task reaches the cached grid.
    execute_script <<~JS
      document.addEventListener("turbo:morph", () => {
        document.documentElement.dataset.projectRailRefreshed = "true"
      }, { once: true })
      const stream = document.createElement("turbo-stream")
      stream.setAttribute("action", "refresh")
      document.documentElement.appendChild(stream)
    JS
    assert_selector "html[data-project-rail-refreshed='true']", wait: 10
    assert_selector ".task-row", text: "Filter navigation draft", count: 1
    assert_field "New idea", with: ""
    assert_no_selector ".chip"
    assert_equal 0, page.evaluate_script("document.querySelector('[data-composer-target=files]').files.length")
    folder = stage_dir(filtered, "1-inbox").children
                                            .find { |child| child.basename.to_s.start_with?("filter-navigation-draft") }
    assert folder&.join("assets", "image1.png")&.file?,
           "the attachment preserved across filtering must remain submittable"

    # Rails consumes flash on the redirect GET. A later filesystem refresh
    # must not erase that acknowledgement.
    execute_script <<~JS
      window.noticeRefreshFinished = false
      document.addEventListener("turbo:morph", () => {
        window.noticeRefreshFinished = true
      }, { once: true })
      const stream = document.createElement("turbo-stream")
      stream.setAttribute("action", "refresh")
      document.documentElement.appendChild(stream)
    JS
    Timeout.timeout(5) do
      sleep 0.01 until page.evaluate_script("window.noticeRefreshFinished")
    end
    assert_selector ".flash-notice", text: "Idea added", wait: 0

    compose_idea "Next idea"
    submit_idea
    assert_selector ".flash-notice", text: "Idea added to #{@project}", wait: 5

    click_link "+ Add project"
    assert_current_path "/projects"
    assert_no_selector ".flash-notice", wait: 0
  end

  test "a project deep link lands filtered with the composer preselected" do
    second = create_hive_project!("second-app")
    create_task!(@project, "Demo deep task")
    create_task!(second, "Second deep task")
    sign_in!

    visit "/?project=#{@project}"
    assert_selector ".project-section[data-project-name='#{@project}']"
    assert_selector ".project-section[data-project-name='second-app']", count: 0
    assert_equal @project, find(".composer select[name='project']").value,
                 "a filtered deep link must preselect the composer"

    # Ghost link (renamed/forgotten project): never an empty grid — fall
    # back to All projects and clean the URL.
    visit "/?project=ghost-app"
    assert_selector ".project-section[data-project-name='#{@project}']"
    assert_selector ".project-section[data-project-name='second-app']"
    assert_selector ".project-nav-item.active", text: "All projects"
    refute_includes page.current_url, "ghost-app",
                    "the dead filter must not survive in the URL"
  end

  test "browser history keeps a filtered page and composer project aligned" do
    first = create_hive_project!("history-first-app")
    second = create_hive_project!("history-second-app")
    create_task!(first, "First history task")
    create_task!(second, "Second history task")
    sign_in!
    visit grid_path

    click_project_filter(first)
    assert_selector ".project-nav a.active[data-project-filter-name-param='#{first}']"
    assert_no_selector ".project-section[data-project-name='#{second}']", visible: :all
    assert_equal first, composer_project

    click_project_filter(second)
    assert_selector ".project-nav a.active[data-project-filter-name-param='#{second}']"
    assert_no_selector ".project-section[data-project-name='#{first}']", visible: :all
    assert_equal second, composer_project

    page.go_back
    assert_selector ".project-nav a.active[data-project-filter-name-param='#{first}']"
    assert_no_selector ".project-section[data-project-name='#{second}']", visible: :all
    assert_equal first, composer_project,
                 "Back must not leave the permanent composer targeting the later project"

    page.go_forward
    assert_selector ".project-nav a.active[data-project-filter-name-param='#{second}']"
    assert_no_selector ".project-section[data-project-name='#{first}']", visible: :all
    assert_equal second, composer_project,
                 "Forward must restore the filtered project's submission target"

    # Model a history restore that is superseded before Turbo renders it. The
    # next explicit visit must win over the abandoned history selection.
    page.execute_script(<<~JS)
      window.history.pushState({}, "", "?project=#{first}")
      window.dispatchEvent(new PopStateEvent("popstate"))
    JS
    assert_equal first, composer_project
    click_project_filter(second)
    assert_selector ".project-nav a.active[data-project-filter-name-param='#{second}']"
    assert_equal second, composer_project,
                 "An explicit visit must clear an abandoned history selection"
  end

  test "grid updates preserve scroll position and composer state" do
    # Enough rows to overflow the viewport so window scroll is meaningful.
    30.times { |n| create_task!(@project, "Filler idea number #{n}") }
    sign_in!
    visit grid_path
    assert_selector ".task-row", text: "Filler idea number 29", wait: 10
    wait_for_live_status
    fill_in "New idea", with: "half-typed thought"

    # Window scroll is unobservable through user-facing APIs — the sanctioned
    # JS exception, used only to position and read scrollY.
    page.execute_script("window.scrollTo(0, 400)")
    scrolled_to = page.evaluate_script("window.scrollY")
    assert_operator scrolled_to, :>, 0, "the grid must overflow the viewport for this test to mean anything"

    create_task!(@project, "Live arrival probe")
    assert_selector ".task-row", text: "Live arrival probe", wait: 10

    assert_equal scrolled_to, page.evaluate_script("window.scrollY"),
                 "a grid update must not yank the operator back to the top"
    assert_equal "half-typed thought", find("textarea[aria-label='New idea']").value,
                 "a grid update must not clear the composer"
  end

  test "normal task pages do not load unrelated logs" do
    slug = create_task!(@project, "Unrelated log probe")
    log_dir = Pathname(ENV["HIVE_TEST_HOME_ROOT"]).join("repos", @project, ".hive-state", "logs", slug)
    log_dir.mkpath
    log_dir.join("stage-20260611T000000Z.log").write("unrelated legacy log\n")

    sign_in!
    visit "/tasks/#{@project}/#{slug}"

    assert_no_selector "turbo-frame[id^='task-log-']"
    assert_no_selector "pre[data-tail-follow]"
    assert_no_text "unrelated legacy log"
  end

  test "receipt-correlated log pane follows, pauses, resumes, and morphs in place" do
    slug = create_task!(@project, "Receipt log probe")
    store = Hive::Attempts::Repository.open_default
    attempt_id = "receipt-attempt-#{SecureRandom.hex(4)}"
    writer = store.log_archive.open_writer(attempt_id)
    writer.append("stdout", (1..120).map { |n| "line #{n}" }.join("\n") + "\n")
    writer.close
    reference = Hive::OutputReference.build(
      store.log_archive.hot_path(attempt_id), root: store.root
    )
    original = Hive::TaskWorkspace::Builder.instance_method(:semantic)
    replacement = lambda do
      original.bind_call(self).tap do |value|
        value["headline"] = {
          "state" => "needs_attention", "label" => "Needs recovery",
          "explanation" => "Receipt-correlated failure"
        }
        value["diagnostic"] = {
          "state" => "current", "summary" => "Receipt-correlated failure",
          "log" => {
            "state" => "current", "quality" => "receipt_correlated",
            "reference" => reference
          }
        }
      end
    end
    Hive::TaskWorkspace::Builder.define_method(:semantic, &replacement)

    sign_in!
    visit "/tasks/#{@project}/#{slug}"
    frame = find("turbo-frame[data-diagnostic-log-src]", visible: :all, wait: 5)
    refute frame[:src], "the exact log must remain unloaded until disclosure"
    find("details[data-workspace-disclosure-key='troubleshooting'] > summary").click
    find("details[data-workspace-disclosure-key='diagnostic-log'] summary").click
    pane = find("pre[data-tail-follow]", wait: 5)
    assert pane.text.include?("line 120"), "the receipt-correlated tail must show its newest line"
    assert_selector "pre[data-tail-follow][data-following]", wait: 5

    distance_from_bottom = page.evaluate_script(
      "(() => { const p = document.querySelector('pre[data-tail-follow]'); return p.scrollHeight - p.scrollTop - p.clientHeight; })()"
    )
    assert_operator distance_from_bottom, :<=, 8, "the pane must start pinned to the receipt tail"

    page.execute_script("document.querySelector('pre[data-tail-follow]').scrollTop = 0")
    ticks = page.evaluate_script("Number(document.querySelector(\"turbo-frame[id^='task-log-']\").dataset.pollTicks || 0)")
    assert_selector "turbo-frame[id^='task-log-'][data-poll-ticks='#{ticks + 2}']", wait: 10
    assert_selector "pre[data-tail-follow][data-following='false']"
    assert_equal 0, page.evaluate_script("document.querySelector('pre[data-tail-follow]').scrollTop"),
                 "reading position must survive lazy-log poll ticks"

    page.execute_script("const p = document.querySelector('pre[data-tail-follow]'); p.scrollTop = p.scrollHeight; p.__sameNode = true")
    assert_selector "pre[data-tail-follow][data-following='true']", wait: 10
    assert page.evaluate_script("document.querySelector('pre[data-tail-follow]').__sameNode"),
           "an exact-log poll reload must morph the pane instead of replacing it"

    select "Errors", from: "Show"
    assert_selector "[data-task-log-target='announcement'][role='status'][aria-live='polite']", text: "No messages match", visible: :all
    assert_selector "[data-task-log-target='feedback']", text: "No messages match"
    page.execute_script(<<~JS)
      window.logFrameLoads = 0
      document.body.dataset.logFrameLoads = "0"
      document.querySelector("turbo-frame[id^='task-log-']").addEventListener("turbo:frame-load", () => { window.logFrameLoads++; document.body.dataset.logFrameLoads = window.logFrameLoads })
      document.querySelector("turbo-frame[id^='task-log-']").reload()
    JS
    assert_selector "body[data-log-frame-loads='1']", wait: 5
    assert page.evaluate_script("window.logFrameLoads > 0"), "the filter assertion must follow a completed reload"
    assert_equal "", find("[data-task-log-target='announcement']", visible: :all).text(:all), "background reloads must leave announcements empty"
    assert_equal "errors", find_field("Show").value
    assert_selector "[data-task-log-target='feedback']", text: "No messages match"
    select "All activity", from: "Show"
    fill_in "Find in log", with: "line 120"
    assert_selector ".task-log-entry:not([hidden])", count: 1
    page.execute_script(<<~JS)
      window.logFrameLoads = 0
      document.body.dataset.logFrameLoads = "0"
      document.querySelector("turbo-frame[id^='task-log-']").reload()
    JS
    assert_selector "body[data-log-frame-loads='1']", wait: 5
    assert page.evaluate_script("window.logFrameLoads > 0")
    assert_equal "line 120", find_field("Find in log").value
    assert_selector ".task-log-entry:not([hidden])", count: 1

    # Turbo retains entry nodes while replacing their text in a morph.
    page.execute_script("document.querySelector('.task-log-message').textContent = 'Fresh retained entry'")
    fill_in "Find in log", with: "Fresh retained entry"
    assert_selector ".task-log-entry:not([hidden])", text: "Fresh retained entry", count: 1

  ensure
    Hive::TaskWorkspace::Builder.define_method(:semantic, original) if original
    writer&.close unless writer&.closed?
  end

  test "artifact open state survives a pushed morph while content stays live" do
    slug = create_task!(@project, "Artifact probe")
    folder = stage_dir(@project, "1-inbox").join(slug)
    folder.join("brainstorm.md").write("first draft\n")

    sign_in!
    visit "/tasks/#{@project}/#{slug}"
    second = find("details[data-artifact-name='brainstorm.md']", wait: 5)
    wait_for_live_status
    refute second[:open], "only the first artifact starts open"
    second.find("summary").click
    assert second[:open], "clicking the summary must expand the artifact"

    # Change the artifact on disk and force a status change → broadcast →
    # morph. The open choice must survive AND the content must update —
    # preservation may not come at the price of staleness.
    folder.join("brainstorm.md").write("first draft\nsecond draft line\n")
    create_task!(@project, "Refresh trigger")
    assert_text "second draft line", wait: 10
    assert find("details[data-artifact-name='brainstorm.md']")[:open],
           "the operator's open choice must survive the morph"
  end

  test "task page shows captured visual demo media" do
    slug = create_task!(@project, "Media probe")
    folder = stage_dir(@project, "1-inbox").join(slug)
    write_media_manifest(folder, captured_media_manifest)
    media_dir = folder.join("media")
    File.binwrite(media_dir.join("01-home.png"), png_bytes)
    File.binwrite(media_dir.join("demo.gif"), gif_bytes)

    sign_in!
    visit "/tasks/#{@project}/#{slug}"

    assert_selector "section.demo h2", text: "Demo", wait: 5
    assert_selector "section.demo img[alt='Home page after load']", visible: true
    assert_selector "section.demo img[alt='Dark mode toggle']", visible: true
    assert_link "View / annotate on screenote", href: "https://screenote.test/shot"
  end

  test "task page shows failed demo capture without images" do
    slug = create_task!(@project, "Failed media probe")
    folder = stage_dir(@project, "1-inbox").join(slug)
    write_media_manifest(folder, {
      "schema" => 1,
      "status" => "failed",
      "reason" => "dev server did not boot",
      "surface" => "ui",
      "items" => []
    })

    sign_in!
    visit "/tasks/#{@project}/#{slug}"

    assert_selector ".demo-banner", text: /Demo capture failed/, wait: 5
    assert_selector ".demo-banner", text: /dev server did not boot/
    assert_no_selector "section.demo img"
  end

  test "a new question round replaces the Q&A form cleanly" do
    folder = move_to_brainstorm(create_task!(@project, "Round probe"))
    folder.join("brainstorm.md").write("### Q1. Scope?\n\n### A1.\n\n<!-- WAITING -->\n")
    sign_in!
    visit "/tasks/#{@project}/#{folder.basename}"
    assert_selector "form[id='qa-form-1']", wait: 5
    wait_for_live_status
    find("details.intervene summary").click
    find("#intervene-form textarea[name='message']").fill_in with: "Answer for Q1 only"

    # The agent answers Q1 and asks Q2 — the open set changes [1] → [2].
    folder.join("brainstorm.md").write(
      "### Q1. Scope?\n\n### A1.\nDone\n\n### Q2. Deadline?\n\n### A2.\n\n<!-- WAITING -->\n"
    )
    create_task!(@project, "Round trigger")

    assert_selector "form[id='qa-form-2']", wait: 10
    # Capybara assertions carry no custom messages; the selectors are the doc:
    # the previous round's form must not linger, and exactly one form remains.
    assert_selector "form[id='qa-form-1']", count: 0
    assert_selector "form[id^='qa-form-']", count: 1
    assert_selector ".qa-question", text: /Deadline/
    assert_equal "", find("#intervene-form textarea[name='message']", visible: :all).value
  end

  test "checkpoint-less Q&A remains enabled across a pushed morph refresh" do
    folder = move_to_brainstorm(create_task!(@project, "Focus probe"))
    folder.join("brainstorm.md").write("### Q1. Scope?\n\n### A1.\n\n<!-- WAITING -->\n")
    sign_in!
    visit "/tasks/#{@project}/#{folder.basename}"

    field = find_field("Answer to question 1", disabled: false, wait: 5)
    wait_for_live_status
    field.fill_in with: "typing slowly"
    # Change the task's OWN visible context without changing the bound question,
    # then force a broadcast → morph. Waiting for that updated context proves the
    # morph actually landed before we assert the bound answer remains usable.
    idea_path = folder.join("idea.md")
    idea_path.write(idea_path.read.gsub("Focus probe", "Context refreshed"))
    create_task!(@project, "Refresh trigger")
    assert_selector ".idea-text", text: /Context refreshed/, wait: 10
    assert_field "Answer to question 1", disabled: false, with: "typing slowly"
  end

  test "pasting an image attaches it like the TUI" do
    sign_in!
    compose_idea "Pasted screenshot"

    # Clipboard paste cannot be driven by real input in headless automation;
    # a synthetic paste event with a DataTransfer file is the sanctioned
    # last-resort JS here (house rule 7's explicit exception). Everything
    # downstream — Stimulus handler, renaming, chip, form submit — is real.
    execute_script(<<~JS)
      const input = document.querySelector("textarea[name='text']")
      const data = new DataTransfer()
      data.items.add(new File([new Uint8Array([137,80,78,71,13,10,26,10])], "shot.png", { type: "image/png" }))
      const event = new ClipboardEvent("paste", { clipboardData: data, bubbles: true, cancelable: true })
      input.dispatchEvent(event)
    JS

    assert_field "New idea", with: /\[image1\]/,
                 wait: 5
    assert_selector ".chip", text: "image1", count: 1

    submit_idea
    assert_selector ".flash-notice", text: "Idea added", wait: 5
    folder = stage_dir(@project, "1-inbox").children
                                           .find { |c| c.basename.to_s.start_with?("pasted-screenshot") }
    assert folder.join("assets", "image1.png").file?, "the pasted image must land in assets/"
  end

  private

  def system_plan_review_details
    summary = {
      "applicable" => true, "review_id" => "pr-#{'a' * 64}", "version" => 2,
      "observation_digest" => "e" * 64, "task_generation" => "generation-1",
      "plan_digest" => "b" * 64, "policy_fingerprint" => "c" * 64,
      "computed_level" => "mandatory", "effective_level" => "mandatory",
      "state" => "awaiting_decision", "outcome" => nil, "degraded" => false,
      "degradation_reason" => nil, "attempt_count" => 2,
      "current_attempt_id" => "pra-#{'d' * 64}",
      "coverage_counts" => {
        "requested" => 0, "completed" => 2, "failed" => 0,
        "unsupported" => 0, "waived" => 0
      },
      "finding_counts" => {
        "open" => 1, "approved" => 0, "answered" => 0, "declined" => 0, "incorporated" => 0,
        "verified" => 0, "resolved" => 0, "waived" => 0, "total" => 1,
        "open_gated" => 0, "open_manual" => 1, "fyi" => 0
      },
      "blockers" => [ { "owner" => "operator", "reason" => "manual finding" } ],
      "blocker_owner" => "operator", "blocker_reason" => "manual finding",
      "required_action" => "answer manual plan finding", "retry_at" => nil,
      "routes" => [], "artifacts" => {},
      "freshness" => { "status" => "current", "reason" => nil },
      "execution_allowed" => false
    }
    finding = {
      "fingerprint" => "prf-#{'f' * 64}", "source" => "whole_document",
      "classification" => "manual", "risk" => "high",
      "title" => "Choose the rollback boundary",
      "description" => "The plan needs an operator answer.",
      "evidence" => {
        "path" => "plan.md", "start_line" => 1, "end_line" => 1,
        "anchor_digest" => "1" * 64
      },
      "lifecycle" => "open", "display_order" => 1
    }
    {
      "summary" => summary, "coverage" => [], "findings" => [ finding ],
      "routes" => [], "artifacts" => []
    }
  end

  def with_replaced_task_method(name, replacement)
    original = Task.instance_method(name)
    Task.define_method(name, replacement)
    yield
  ensure
    Task.define_method(name, original)
  end

  # Turbo refreshes the project rail and composer select while this test is
  # using them. Query and click in one JavaScript turn so a refresh cannot
  # detach a Capybara node between lookup and Playwright's action.
  def click_project_filter(name, timeout: 5)
    target = name.to_s.to_json
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      clicked = page.evaluate_script(<<~JS)
        (() => {
          const link = Array.from(document.querySelectorAll(".project-nav a:not(.project-nav-add)"))
            .find((node) => node.dataset.projectFilterNameParam === #{target})
          if (!link) return false
          link.click()
          return true
        })()
      JS
      return if clicked
      raise "project filter #{name.inspect} never appeared" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.05
    end
  end

  def pick_composer_files(sizes)
    execute_script(<<~JS, sizes)
      const transfer = new DataTransfer()
      arguments[0].forEach((size, index) => {
        const bytes = new Uint8Array(size)
        transfer.items.add(new File([bytes], `upload-${index + 1}.png`, { type: "image/png" }))
      })
      const picker = document.querySelector("[data-composer-target=picker]")
      picker.files = transfer.files
      picker.dispatchEvent(new Event("change", { bubbles: true }))
    JS
  end

  def composer_project
    page.evaluate_script("document.querySelector(\".composer select[name='project']\")?.value")
  end

  def fixture_image
    path = File.join(ENV["HIVE_TEST_HOME_ROOT"], "fixture.png")
    unless File.exist?(path)
      png = [ 137, 80, 78, 71, 13, 10, 26, 10 ].pack("C*")
      File.binwrite(path, png + "fake-png-body")
    end
    path
  end

  def write_media_manifest(folder, manifest)
    media_dir = folder.join("media")
    media_dir.mkpath
    media_dir.join("manifest.json").write("#{JSON.pretty_generate(manifest)}\n")
  end

  def captured_media_manifest
    {
      "schema" => 1,
      "status" => "captured",
      "surface" => "ui",
      "items" => [
        {
          "file" => "01-home.png",
          "type" => "still",
          "caption" => "Home page after load",
          "screenote_url" => "https://screenote.test/shot"
        },
        {
          "file" => "demo.gif",
          "type" => "gif",
          "caption" => "Dark mode toggle",
          "screenote_url" => nil,
          "screenote_skipped_reason" => "Screenote is not connected; run `hive connect screenote`."
        }
      ]
    }
  end

  def png_bytes
    [ 137, 80, 78, 71, 13, 10, 26, 10 ].pack("C*") + "fake-png-body"
  end

  def gif_bytes
    "GIF89a\x01\x00\x01\x00\x80\x00\x00\x00\x00\x00\xff\xff\xff,\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02D\x01\x00;".b
  end
end
