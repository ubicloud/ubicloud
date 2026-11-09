$(function () {
  setupAutoRefresh();
  setupCountdownButtons();
  setupScrollToBottom();
  setupDatePicker();
  setupFormOptionUpdates();
  setupPlayground();
  setupMetricsCharts();
  setupBillingUsageChart();
  setupPgConfigCard();
  setupStructuredDataCard();
  setupLogDestinationForm();
});

$(".toggle-mobile-menu").on("click", function (event) {
  let menu = $("#mobile-menu")
  if (menu.prop("hidden")) {
    menu.prop("hidden", false);
    // Force a reflow so the transition runs after the menu is displayed
    menu[0].offsetWidth;
    menu.addClass("mobile-menu-open");
  } else {
    menu.removeClass("mobile-menu-open")
    setTimeout(function () {
      menu.prop("hidden", true);
    }, 300);
  }
});

// Switch the theme in place, because the page may be a form error rendered at a
// URL that only accepts POST, which the redirect back can't load.
$(".theme-switcher form").on("submit", function (event) {
  // Charts pick their theme on page load.
  if (window.echarts) {
    return;
  }

  event.preventDefault();
  const form = this;
  fetch(form.action, {method: "POST", body: new URLSearchParams(new FormData(form)), redirect: "manual"})
    .then(response => {
      if (response.type !== "opaqueredirect") {
        throw new Error(`Response status: ${response.status}`);
      }

      document.documentElement.className = `theme-${form.action.split("/").pop()}`;
      $(".theme-switcher button").attr("aria-checked", "false");
      $(form).find("button").attr("aria-checked", "true");
    })
    .catch(() => form.submit());
});

$(".cache-group-row").on("click", function (event) {
  let repository = $(this).data("repository");
  $(this).toggleClass("active");
  $(".cache-group-" + repository).prop("hidden", (i, hidden) => !hidden);
});


$(document).click(function () {
  $(".dropdown").removeClass("active");
});

$(".dropdown").on("click", function (event) {
  event.stopPropagation();
  $(this).toggleClass("active");
});

$("button[role=switch]").on("click", function (event) {
  $(this).attr("aria-checked", (i, checked) => (checked === "true") ? "false" : "true");
});

$("#tag-membership-add tr, #tag-membership-remove tr").on("click", function (event) {
  let checkbox = $(this).find("input[type=checkbox]");
  if ($(event.target).is("input") || checkbox.prop("disabled")) {
    return;
  }
  checkbox.prop("checked", !checkbox.prop("checked"));
});

$("#ace-template").prop('hidden', true);

var num_aces = 0;
$("#new-ace-btn").on("click", function (event) {
  event.preventDefault();
  num_aces++;
  var template = $('#ace-template').clone().prop('hidden', false).removeAttr('id');
  var pos = 0;
  var id_attr = '';
  template.find('select, input').each(function (i, element) {
    id_attr = 'ace-select-' + num_aces + '-' + pos;
    pos++;
    $(element).attr('id', id_attr);
  });
  template.find('label').attr('for', id_attr);
  template.insertBefore('#access-control-entries tbody tr:last');
});

$(".delete-btn").on("click", function (event) {
  let confirmation = $(this).data("confirmation");
  let confirmationMessage = $(this).data("confirmation-message") || "Are you sure to delete?";

  if (confirmation) {
    if (prompt(`${confirmationMessage}\nPlease type "${confirmation}" to confirm deletion`, "") != confirmation) {
      alert("Could not confirm resource name");
      event.preventDefault();
      return;
    }
  } else if (!confirm(confirmationMessage)) {
    event.preventDefault();
    return;
  }

  return true;
});

$(".restart-btn").on("click", function (event) {
  if (!confirm("Are you sure to restart?")) {
    event.preventDefault();
  }
});

$(".copyable-content").on("click", ".copy-button", function (event) {
  let parent = $(this).parent();
  let content = parent.data("content");
  let message = parent.data("message");
  navigator.clipboard.writeText(content);

  if (message) {
    notification(message);
  }
})

$(".revealable-button").on("click", function () {
  $(this).closest(".revealable-content").toggleClass("active");
})

$(".back-btn").on("click", function (event) {
  event.preventDefault();
  history.back();
})

function notification(message) {
  let container = $("#notification-template").parent();
  let newNotification = $("#notification-template").clone().removeAttr("id");
  newNotification.find("p").text(message);
  newNotification.appendTo(container).prop("hidden", false);
  // Force a reflow so the transition runs after the notification is displayed
  newNotification[0].offsetWidth;
  newNotification.addClass("shown");

  setTimeout(function () {
    newNotification.remove();
  }, 2000);
}

function setupAutoRefresh() {
  $("div.auto-refresh").each(function () {
    const interval = $(this).data("interval");
    setTimeout(function () {
      location.reload();
    }, interval * 1000);
  });
}

function setupCountdownButtons() {
  $("[data-countdown-until]").each(function () {
    const button = $(this);
    const label = button.text().trim();
    const retryAtMs = parseInt(button.data("countdown-until"), 10) * 1000;

    function tick() {
      const remainingSeconds = Math.ceil((retryAtMs - Date.now()) / 1000) + 1;
      if (remainingSeconds <= 0) {
        button.prop("disabled", false).text(label);
        return;
      }
      // Zero-padded and tabular-nums so the button doesn't jitter as digits change.
      const padded = String(remainingSeconds).padStart(2, "0");
      const countdown = $("<span>", {class: "countdown", text: padded});
      button.empty().append(document.createTextNode(label + " ("), countdown, document.createTextNode("s)"));
      setTimeout(tick, 1000);
    }

    tick();
  });
}

function setupScrollToBottom() {
  $("[data-scroll-to-bottom]").each(function () {
    this.scrollTop = this.scrollHeight;
  });
}

function setupDatePicker() {
  if (!$.prototype.flatpickr) { return; }

  $(".datepicker").each(function () {
    let options = {
      enableTime: true,
      time_24hr: true,
      altInput: true,
      altFormat: "F j, Y H:i \\U\\T\\C",
      dateFormat: "Y-m-d H:i",
      monthSelectorType: "static",
      parseDate(dateStr, dateFormat) {
        // flatpicker uses browser timezone, but we want to customer to select UTC
        date = new Date(dateStr);
        return new Date(date.getUTCFullYear(), date.getUTCMonth(),
          date.getUTCDate(), date.getUTCHours(),
          date.getUTCMinutes(), date.getUTCSeconds());
      }
    };

    if ($(this).data("maxdate")) {
      options.maxDate = $(this).data("maxdate");
    }
    if ($(this).data("mindate")) {
      options.minDate = $(this).data("mindate");
    }
    if ($(this).data("defaultdate")) {
      options.defaultDate = $(this).data("defaultdate");
    }
    if ($(this).data("dateformat")) {
      options.dateFormat = $(this).data("dateformat");
    }

    $(this).flatpickr(options);
  });
}

$(".fork-icon").on("click", function () {
  let target_datetime = $(this).data("target-datetime");
  date_picker = flatpickr("#restore_target", {enableTime: true, dateFormat: "Y-m-d H:i"})
  date_picker.setDate(target_datetime, true);

  $("#restore_target").prop("hidden", false).addClass("flashing");
  setTimeout(() => {
    $("#restore_target").removeClass("flashing");
  }, 2000);
})

$(".connection-info-format-selector select, .connection-info-format-selector input").on('change', function() {
  let format = $(".connection-info-format-selector select").val();
  let port = $(".connection-info-format-selector input[name=use_pgbouncer]").is(":checked") ? "6432" : "5432";
  let suffix = $(".connection-info-format-selector input[name=use_private_dns]").is(":checked") ? "-private" : "";
  let reveal_status = $(".connection-info-box:not([hidden])").find(".revealable-content").hasClass('active')

  $(".connection-info-box").prop("hidden", true);
  $(".connection-info-box-" + format + "-" + port + suffix).find(".revealable-content").toggleClass('active', reveal_status);
  $(".connection-info-box-" + format + "-" + port + suffix).prop("hidden", false);
});


function setupFormOptionUpdates() {
  $('#creation-form').on('change', 'input', function () {
    let name = $(this).attr('name');
    option_dirty[name] = $(this).val().replace(/\./g, '-');

    if ($(this).attr('type') !== 'radio') {
      return;
    }
    redrawChildOptions(name);
  });
}

function redrawChildOptions(name) {
  if (option_children[name]) {
    let value = $("input[name=" + name + "]:checked").val().replace(/\./g, '-');
    let classes = $("input[name=" + name + "]:checked").parent().attr('class');
    classes = classes ? classes.split(" ") : [];
    classes = classes.concat("form_" + name, "form_" + name + "_" + value).map((c) => "." + $.escapeSelector(c)).join('');

    option_children[name].forEach(function (child_name) {
      let child_type = document.getElementsByName(child_name)[0].nodeName.toLowerCase();
      if (child_type == "input") {
        child_type = "input_" + document.getElementsByName(child_name)[0].type.toLowerCase();
      }

      let elements2select = [];
      // Options the server marked as unavailable stay disabled and
      // unselectable, whichever parent option is chosen.
      let available = ":not(.option-unavailable)";

      switch (child_type) {
        case "input_radio":
          $("input[name=" + child_name + "]").parent().prop('hidden', true)
          $("input[name=" + child_name + "]").prop('disabled', true).prop('checked', false).prop('selected', false);
          $("input[name=" + child_name + "]").parent(classes).prop('hidden', false)
          $("input[name=" + child_name + "]").parent(classes + available).children("input[name=" + child_name + "]").prop('disabled', false);

          if (option_dirty[child_name]) {
            elements2select = $("input[name=" + child_name + "][value=\"" + option_dirty[child_name] + "\"]").parent(classes + available);
          }

          if (elements2select.length == 0) {
            option_dirty[child_name] = null;
            elements2select = $("input[name=" + child_name + "]").parent(classes + available);
          }

          if (elements2select.length == 0) {
            elements2select = $("input[name=" + child_name + "]").parent(classes);
          }

          elements2select[0].children[0].checked = true;
          break;
        case "input_checkbox":

          break;
        case "select":
          $("select[name=" + child_name + "]").children().prop('hidden', true).prop('disabled', true).prop('checked', false).prop('selected', false);
          $("select[name=" + child_name + "]").children(".always-visible, " + classes).prop('hidden', false).prop('disabled', false);

          if (option_dirty[child_name]) {
            elements2select = $("select[name=" + child_name + "]").children(classes + "[value=\"" + option_dirty[child_name] + "\"]");
          }

          if (elements2select.length == 0) {
            option_dirty[child_name] = null;
            elements2select = $("select[name=" + child_name + "]").children(".always-visible, " + classes);
          }

          elements2select[0].selected = true;
          break;
      }

      redrawChildOptions(child_name);
    });
  }
}

function setupPlayground() {
  if ($(document).attr('title') !== 'Ubicloud - Playground') {
    return;
  }

  const previous_messages = [];
  const previous_message_containers = [];

  // Initialize the model selector based on the location hash.
  const hash = window.location.hash.slice(1);
  if (hash !== '') {
    const $select = $('#inference_endpoint');
    const $option = $select.find('option').filter(function () {
      return $(this).data('id') === hash;
    });
    if ($option.length > 0) {
      $select.val($option.val()).trigger('change');
    }
  }

  // Disable the file input if the selected model is not multimodal.
  function update_file_input_state() {
    const selected_option = $('#inference_endpoint option:selected');
    const tags = JSON.parse(selected_option.attr('data-tags') || '{}');
    const is_multimodal = tags['multimodal'] || false;
    $('#inference_files').prop('disabled', !is_multimodal);
  }
  update_file_input_state();
  $('#inference_endpoint').on('change', update_file_input_state);

  $("#inference_new_chat").click(() => {
    for (const container of previous_message_containers) {
      container.remove();
    }
    previous_messages.splice(0);
    previous_message_containers.splice(0);
    $("#inference_previous_empty").prop("hidden", false);
  });

  // Show reasoning in a different style.
  const reasoningExtension = {
    name: "reasoning",
    level: "block",
    format_reasoning(text) {
      text = text.trim().replace(/\n+/g, '<br>');
      if (text.length > 0) {
        return `
          <div class="reasoning">
            <div>Reasoning</div>
            ${text}
          </div>`;
      }
      return "";
    },
    tokenizer(src) {
      const match = src.match(/^<think>([\s\S]+?)(?:<\/think>|$)/);
      if (match) {
        return {
          type: "reasoning",
          raw: match[0],
          text: match[1].trim(),
        };
      }
      return false;
    },
    renderer(token) {
      if (token.type === "reasoning") {
        return reasoningExtension.format_reasoning(token.text);
      }
    }
  };
  marked.use({ extensions: [reasoningExtension] });

  function readFileAsDataURL(file) {
    return new Promise((resolve, reject) => {
      const reader = new FileReader();
      reader.onload = () => resolve(reader.result);
      reader.onerror = reject;
      reader.readAsDataURL(file);
    });
  }
  async function readFilesFromInput(input) {
    if (input.disabled) {
      return [];
    }
    const files = Array.from(input.files);
    const contents = [];
    for (const file of files) {
      const result = await readFileAsDataURL(file);
      const mimeType = file.type;
      if (mimeType.startsWith("image/")) {
        contents.push({
          type: "image_url",
          image_url: { url: result },
        });
      } else if (mimeType === "application/pdf") {
        contents.push({
          type: "file",
          file: { filename: file.name, file_data: result },
        });
      } else {
        throw new Error(`Unsupported file type ${mimeType} for file ${file.name}. Only images and PDFs are supported.`);
      }
    }
    return contents;
  }

  function appendMessage(message, show_processing = false) {
    const role = message.role;
    const text = message.content[0].text;
    const message_id = previous_messages.length;
    // The `clipboard-document` and `check` icons from https://heroicons.com.
    const COPY_ICON = '<path stroke-linecap="round" stroke-linejoin="round" d="M15.75 17.25v3.375c0 .621-.504 1.125-1.125 1.125h-9.75a1.125 1.125 0 0 1-1.125-1.125V7.875c0-.621.504-1.125 1.125-1.125H6.75a9.06 9.06 0 0 1 1.5.124m7.5 10.376h3.375c.621 0 1.125-.504 1.125-1.125V11.25c0-4.46-3.243-8.161-7.5-8.876a9.06 9.06 0 0 0-1.5-.124H9.375c-.621 0-1.125.504-1.125 1.125v3.5m7.5 10.375H9.375a1.125 1.125 0 0 1-1.125-1.125v-9.25m12 6.625v-1.875a3.375 3.375 0 0 0-3.375-3.375h-1.5a1.125 1.125 0 0 1-1.125-1.125v-1.5a3.375 3.375 0 0 0-3.375-3.375H9.75"></path>';
    const CHECK_ICON = '<path stroke-linecap="round" stroke-linejoin="round" d="m4.5 12.75 6 6 9-13.5" />';
    const PROCESSING_STATUS = "<span class='mask-sweep'>Processing...</span>";
    const num_files = message.content.length - 1;
    const $new_message = $(`
      <div class="message">
        <div>${role}</div>
        <div id="inference_message_${message_id}">${text}</div>
        <div>${num_files > 0 ? `Attached ${num_files} file(s).` : ""}</div>
        <div id="inference_message_info_${message_id}">${show_processing ? PROCESSING_STATUS : ""}</div>
        <div>
          <div id="copy_inference_message_${message_id}">
            <svg id="inference_icon_${message_id}" xmlns="http://www.w3.org/2000/svg" fill="none" viewBox="0 0 24 24" stroke-width="2" stroke="currentColor">
              ${COPY_ICON}
            </svg>
          </div>
        </div>
      </div>
    `);
    $("#inference_previous_empty").prop("hidden", true);
    $("#inference_previous").append($new_message);
    previous_message_containers.push($new_message);
    previous_messages.push(message);
    let timeout = undefined;
    $(`#copy_inference_message_${message_id}`).click(() => {
      const content = previous_messages[message_id].content[0].text;
      window.navigator.clipboard.writeText(content);
      $(`#inference_icon_${message_id}`).html(CHECK_ICON);
      clearTimeout(timeout);
      timeout = setTimeout(() => {
        $(`#inference_icon_${message_id}`).html(COPY_ICON);
      }, 1000);
    });
  }

  let controller = null;
  const generate = async () => {
    if (controller) {
      controller.abort();
      $('#inference_submit').text("Submit");
      $('#inference_files').prop('disabled', false);
      controller = null;
      return;
    }

    const system = $('#inference_system').val();
    const prompt = $('#inference_prompt').val();
    const endpoint_name = $('#inference_endpoint').val();
    const api_key = $('#inference_api_key').val();
    const temperature = parseFloat($('#inference_temperature').val()) || 1.0;
    const top_p = parseFloat($('#inference_top_p').val()) || 1.0;

    if (!prompt) {
      alert("Please enter a prompt.");
      return;
    }
    if (!endpoint_name) {
      alert("Please select an inference endpoint.");
      return;
    }
    if (!api_key) {
      alert("Please select an inference api key.");
      return;
    }

    const endpoint_url = $('#inference_endpoint option:selected').attr('data-url');

    const messages = [];
    if (system.length > 0) {
      messages.push({ role: "system", content: system });
    }
    messages.push(...previous_messages);
    let file_contents;
    try {
      file_contents = await readFilesFromInput(document.getElementById('inference_files'));
    } catch (error) {
      alert(`Failed to read file(s): ${error.message || error}`);
      return;
    }
    const user_message = {
      role: "user", content: [
        { type: "text", text: prompt },
        ...file_contents,
      ]
    };
    messages.push(user_message);
    const payload = JSON.stringify({
      model: endpoint_name,
      messages: messages,
      stream: true,
      stream_options: { include_usage: true },
      temperature: temperature,
      top_p: top_p,
    });

    const MAX_PAYLOAD_MB = 50;
    if (payload.length > MAX_PAYLOAD_MB << 20) {
      alert(`The request payload is too large (${payload.length >> 20} MB).`
        + ` Please reduce the size to less than ${MAX_PAYLOAD_MB} MB.`);
      return;
    }

    $("#inference_submit").text("Stop");
    $("#inference_files").prop('disabled', true);
    $("#inference_prompt").val("");
    $("#inference_files").val("");
    appendMessage(user_message);
    appendMessage({
      role: "assistant",
      content: [
        { type: "text", text: "" }, // Placeholder for the response content.
      ]
    }, show_processing = true);
    const assistant_message_id = previous_messages.length - 1;
    const assistant_message = previous_messages[assistant_message_id];
    const $assistant_message_container = $(`#inference_message_${assistant_message_id}`);

    controller = new AbortController();
    const signal = controller.signal;
    let content = "";
    let reasoning_content = "";
    let showing_processing = true;

    try {
      const response = await fetch(`${endpoint_url}/v1/chat/completions`, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: `Bearer ${api_key}`,
        },
        body: payload,
        signal,
      });

      if (!response.ok) {
        throw new Error(`Response status: ${response.status}`);
      }

      const reader = response.body.getReader();
      const decoder = new TextDecoder("utf-8");
      let buffer = "";

      while (true) {
        const { done, value } = await reader.read();
        if (done) break;

        buffer += decoder.decode(value, { stream: true });
        const lines = buffer.split('\n');
        buffer = lines.pop(); // Save last (possibly incomplete) line for next iteration.

        // At the end of stream, buffer will either be empty or contain only '[DONE]',
        // because all complete lines would have been processed and '[DONE]' is a full line.
        // So there is no need to flush or process the buffer after the loop.

        const parsedLines = lines
          .filter((line) => line.startsWith("data:"))
          .map((line) => line.slice(5).trim())
          .filter((line) => line !== "" && line !== "[DONE]")
          .map((line) => { try { return JSON.parse(line); } catch { return null; } })
          .filter((x) => x !== null);

        parsedLines.forEach((parsedLine) => {
          const prompt_tokens = parsedLine?.usage?.prompt_tokens;
          const completion_tokens = parsedLine?.usage?.completion_tokens;
          if (prompt_tokens !== undefined && completion_tokens !== undefined) {
            $(`#inference_message_info_${assistant_message_id}`).text(`Usage: ${prompt_tokens} input tokens and ${completion_tokens} output tokens.`);
          }
          const new_content = parsedLine?.choices?.[0]?.delta?.content;
          const new_reasoning_content = parsedLine?.choices?.[0]?.delta?.reasoning_content ?? parsedLine?.choices?.[0]?.delta?.reasoning;
          if (!new_content && !new_reasoning_content) {
            return;
          }
          content += new_content || "";
          reasoning_content += new_reasoning_content || "";
          assistant_message.content[0].text = content;

          // Scroll to the bottom of the page if the user is near the bottom.
          const scrollTop = window.scrollY || document.documentElement.scrollTop;
          if (document.documentElement.scrollHeight - (scrollTop + window.innerHeight) <= 1) {
            requestAnimationFrame(() => {
              window.scrollTo({ top: document.documentElement.scrollHeight });
            });
          }

          const rendered_response = DOMPurify.sanitize(
            reasoningExtension.format_reasoning(reasoning_content) + marked.parse(content));
          $assistant_message_container.html(rendered_response);
          if (showing_processing) {
            $(`#inference_message_info_${assistant_message_id}`).text("");
            showing_processing = false;
          }
        });
      }
    }
    catch (error) {
      let errorMessage;

      if (signal.aborted) {
        errorMessage = "Request aborted.";
      } else if (error instanceof TypeError && error.message === "Failed to fetch") {
        errorMessage = "Unable to get a response from the endpoint. This may be due to network connectivity or permission-related issues.";
      } else {
        errorMessage = `An error occurred: ${error.message}`;
      }

      $(`#inference_message_info_${assistant_message_id}`).text(errorMessage);
    } finally {
      $("#inference_submit").text("Submit");
      $("#inference_files").prop("disabled", false);
      controller = null;
    }
  };

  $('#inference_submit').on("click", generate);
  $('#inference_config-show_advanced-0').on("change", function() {
    $('#inference_config_advanced_settings').prop("hidden", !$(this).is(":checked"));
  });
}

const metricsCharts = [];
// When set, all charts show this fixed window instead of the relative
// time-range selection. Set by drag-to-zoom, cleared by "Reset zoom" or
// picking a new time range.
let metricsZoomRange = null;
// Metrics are sampled too sparsely to render windows narrower than the
// smallest time-range preset (30 minutes) without gaps.
const MIN_ZOOM_WINDOW_MS = 30 * 60 * 1000;
const darkTheme = getComputedStyle(document.body).colorScheme === 'dark';
const colorPalette = [
  '#5470c6',
  '#91cc75',
  '#fac858',
  '#ee6666',
  '#73c0de',
  '#3ba272',
  '#fc8452'
];

function setupBillingUsageChart() {
  const chartElement = document.querySelector('#billing-usage-chart');
  if (!chartElement) {
    return;
  }

  const data = JSON.parse(chartElement.dataset.usageChart);
  const chart = echarts.init(chartElement, darkTheme ? 'dark' : null);
  const day = 24 * 3600 * 1000;
  const lastDay = new Date(data.month_end_ms - day).getUTCDate();
  const lineColor = darkTheme ? cssVariable('--text-emphasis') : '#1f2937';
  const mutedColor = darkTheme ? cssVariable('--text-muted') : '#6b7280';
  const surfaceColor = darkTheme ? cssVariable('--surface') : '#fff';
  const monthName = new Date(data.month_start_ms).toLocaleDateString('en-US', {month: 'long', timeZone: 'UTC'});
  const shortMonth = new Date(data.month_start_ms).toLocaleDateString('en-US', {month: 'short', timeZone: 'UTC'});
  const money = new Intl.NumberFormat('en-US', {style: 'currency', currency: 'USD', useGrouping: false, roundingMode: 'halfEven'}).format;
  const lastActual = data.actual[data.actual.length - 1];
  const lastProjected = data.projected[data.projected.length - 1];
  const nowMs = lastActual[0];
  const dateLabel = (timestamp) => {
    if (timestamp === nowMs) {
      return 'Today';
    }
    if (timestamp === data.month_start_ms) {
      return `Start of ${monthName}`;
    }
    return `Through ${monthName} ${new Date(timestamp - day).getUTCDate()}`;
  };
  const weekTicks = [1, 8, 15, 22, 29].filter((tick) => tick <= lastDay).map((tick) => data.month_start_ms + (tick - 1) * day);
  const pointLabel = (caption, value, align) => ({
    formatter: `{muted|${caption}}\n{strong|${money(value)}}`,
    position: 'top',
    align,
    distance: 6,
    backgroundColor: surfaceColor,
    padding: [2, 4],
    rich: {
      muted: {color: mutedColor, fontSize: 11, align},
      strong: {color: darkTheme ? cssVariable('--text-strong') : '#111827', fontSize: 13, fontWeight: 'bold', align}
    }
  });

  chart.setOption({
    backgroundColor: 'transparent',
    tooltip: {
      trigger: 'axis',
      ...tooltipColors(),
      formatter: function (params) {
        const [timestamp, value] = params[0].value;
        const projected = (timestamp > nowMs) ? ' <span class="projected">(projected)</span>' : '';
        const capNote = (data.cap_ms != null && timestamp > data.cap_ms) ? '<br/><span class="cap-note">Resources running all month are billed for 672 hours at most.</span>' : '';
        return `<strong>${dateLabel(timestamp)}</strong>${projected}<br/>Subtotal: ${money(value)}${capNote}`;
      }
    },
    xAxis: {
      type: 'time',
      min: data.month_start_ms,
      max: data.month_end_ms,
      splitLine: {show: false},
      axisTick: {customValues: weekTicks},
      axisLabel: {customValues: weekTicks, formatter: (timestamp) => `${shortMonth} ${new Date(timestamp).getUTCDate()}`, color: mutedColor},
      axisLine: {lineStyle: {color: darkTheme ? cssVariable('--border-strong') : '#d1d5db'}}
    },
    yAxis: {
      type: 'value',
      min: 0,
      boundaryGap: [0, '20%'],
      splitLine: {lineStyle: {color: darkTheme ? cssVariable('--border') : '#f3f4f6'}},
      axisLabel: {formatter: (value) => `$${value}`, color: mutedColor}
    },
    grid: {containLabel: true, left: 0, right: 16, top: 40, bottom: 0},
    series: [
      {
        type: 'line',
        data: data.actual,
        showSymbol: false,
        lineStyle: {width: 2, color: lineColor},
        itemStyle: {color: lineColor},
        areaStyle: {color: lineColor, opacity: 0.15},
        markPoint: {
          symbol: 'circle',
          symbolSize: 9,
          itemStyle: {color: lineColor, borderColor: surfaceColor, borderWidth: 2},
          label: pointLabel('Today', lastActual[1], (nowMs - data.month_start_ms < 4 * day) ? 'left' : 'right'),
          data: [{coord: lastActual}]
        }
      },
      {
        type: 'line',
        data: data.projected,
        showSymbol: false,
        lineStyle: {width: 2, color: lineColor, type: 'dashed', opacity: 0.6},
        itemStyle: {color: lineColor},
        areaStyle: {color: lineColor, opacity: 0.05},
        markArea: {
          silent: true,
          itemStyle: {color: 'rgba(148, 163, 184, 0.08)'},
          data: [[{xAxis: nowMs}, {xAxis: data.month_end_ms}]]
        },
        markLine: (data.cap_ms == null) ? undefined : {
          silent: true,
          symbol: 'none',
          lineStyle: {type: 'dashed', color: darkTheme ? cssVariable('--text-subtle') : '#9ca3af', width: 1},
          label: {formatter: '672-hour cap', position: 'end', distance: 6, align: 'right', color: mutedColor, fontSize: 11},
          data: [{xAxis: data.cap_ms}]
        },
        markPoint: {
          symbol: 'circle',
          symbolSize: 7,
          itemStyle: {color: mutedColor},
          label: {...pointLabel(`${shortMonth} ${lastDay}`, lastProjected[1], 'right'), show: data.month_end_ms - nowMs > 2 * day},
          data: [{coord: lastProjected}]
        }
      }
    ]
  });

  window.addEventListener('resize', debounce(chart.resize, 300));
}

function setupMetricsCharts() {
  const metricsContainer = document.querySelector('#metrics-container');
  if (!metricsContainer) {
    return;
  }

  const charts = document.querySelectorAll('#metrics-container [id$="-chart"]');
  const zoomable = metricsContainer.hasAttribute('data-zoomable');

  charts.forEach(chart => {
    const metricKey = chart.getAttribute('data-metric-key');
    const chartInstance = {
      key: metricKey,
      unit: chart.getAttribute('data-metric-unit'),
      zoomable,
      chart: echarts.init(chart, darkTheme ? 'dark' : null)
    };
    metricsCharts.push(chartInstance);
    setupInitialChartOptions(chartInstance);
  });

  updateMetricsCharts();

  $('#metrics-container #time-range').on('change', resetMetricsZoom);
  $('#metrics-container #refresh-button').on('click', updateMetricsCharts);
  $('#metrics-container #reset-zoom-button').on('click', resetMetricsZoom);
  $('#metrics-container #node-filter').on('change', function () {
    for (const chartInstance of metricsCharts) {
      const names = (chartInstance.chart.getOption().series || []).map(series => series.name);
      chartInstance.chart.setOption({ legend: { selected: metricsLegendSelection(names) } });
    }
  });

  $('#metrics-container').on('click', '.maximize-chart-button', function () {
    toggleChartMaximize($(this).closest('.metric-chart-card'));
  });
  $(document).on('keydown', function (event) {
    if (event.key === 'Escape') {
      const maximizedCard = $('#metrics-container .chart-maximized');
      if (maximizedCard.length) {
        toggleChartMaximize(maximizedCard);
      }
    }
  });

  // Reload charts every 5 minutes, unless zoomed into a fixed window.
  setInterval(() => {
    if (!metricsZoomRange) {
      updateMetricsCharts();
    }
  }, 5 * 60 * 1000);
}

function cssVariable(name) {
  return getComputedStyle(document.body).getPropertyValue(name).trim();
}

function tooltipColors() {
  return darkTheme ? {
    backgroundColor: cssVariable('--surface-hover'),
    borderColor: cssVariable('--border-strong'),
    textStyle: { color: cssVariable('--text-strong') }
  } : {};
}

function setupInitialChartOptions(chartInstance) {
  const options = {
    backgroundColor: 'transparent',
    color: colorPalette,
    tooltip: {
      trigger: 'axis',
      ...tooltipColors(),
      formatter: function (params) {
        const isoDate = toLocalISOString(new Date(params[0].value[0]));

        // Build the tooltip HTML
        let html = `<strong>${isoDate}</strong><br/>`;
        params.forEach((item) => {
          const value = unitFormatter(chartInstance.unit, 2)(item.value[1]);
          // Use the series color for the marker
          const colorIndex = item.componentIndex % colorPalette.length;
          html += `
            <span class="series series-${colorIndex}">● ${item.seriesName}</span><span>${value}<br/></span>
          `;
        });
        return html;
      }
    },
    xAxis: {
      type: 'time',
      splitLine: { show: true },
      axisLabel: {
        hideOverlap: true
      }
    },
    yAxis: {
      type: 'value',
      axisLabel: {
        formatter: unitFormatter(chartInstance.unit),
        showMaxLabel: chartInstance.unit === "%"
      },
      min: 0,
      max: (chartInstance.unit === "%") ? 100 : function (value) {
        return Math.max(10, Math.round(1.1 * value.max))
      }
    },
    grid: {
      containLabel: true,
      left: '0%',
      right: '2%',
      top: '10%',
      bottom: '0%',
    },
  }

  if (chartInstance.zoomable) {
    options.toolbox = {
      // Registers drag-to-zoom on the x axis; the empty icons keep the
      // toolbox buttons themselves hidden.
      feature: {
        dataZoom: {
          yAxisIndex: 'none',
          icon: { zoom: 'path://', back: 'path://' }
        }
      }
    };
  }

  chartInstance.chart.setOption(options);
  enableChartZoom(chartInstance);

  if (chartInstance.zoomable) {
    chartInstance.chart.on('datazoom', function (event) {
      // Only user brush selections carry a batch with axis values; the
      // dataZoom actions we dispatch ourselves don't.
      const selection = event.batch && event.batch[0];
      if (!selection || selection.startValue == null || selection.endValue == null) {
        return;
      }
      zoomMetricsCharts(selection.startValue, selection.endValue);
    });
  }

  window.addEventListener('resize', debounce(chartInstance.chart.resize, 300));
}

function enableChartZoom(chartInstance) {
  if (!chartInstance.zoomable) {
    return;
  }
  chartInstance.chart.dispatchAction({
    type: 'takeGlobalCursor',
    key: 'dataZoomSelect',
    dataZoomSelectActive: true
  });
}

function zoomMetricsCharts(startMs, endMs) {
  if (endMs - startMs < MIN_ZOOM_WINDOW_MS) {
    const center = (startMs + endMs) / 2;
    startMs = center - MIN_ZOOM_WINDOW_MS / 2;
    endMs = center + MIN_ZOOM_WINDOW_MS / 2;
    // Expanding the selection can push the window into the future; shift
    // it back so it ends at now.
    const overshoot = endMs - Date.now();
    if (overshoot > 0) {
      startMs -= overshoot;
      endMs -= overshoot;
    }
  }
  metricsZoomRange = { start: new Date(startMs), end: new Date(endMs) };
  $('#metrics-container #reset-zoom-button').prop('hidden', false);
  updateMetricsCharts();
}

function resetMetricsZoom() {
  metricsZoomRange = null;
  $('#metrics-container #reset-zoom-button').prop('hidden', true);
  updateMetricsCharts();
}

function toggleChartMaximize(card) {
  const maximize = !card.hasClass('chart-maximized');
  // The page behind the maximized chart is kept from scrolling via CSS.
  card.toggleClass('chart-maximized', maximize);
  card.find('.maximize-icon').prop('hidden', maximize);
  card.find('.minimize-icon').prop('hidden', !maximize);

  const chart = echarts.getInstanceByDom(card.find('.metric-chart')[0]);
  if (chart) {
    chart.resize();
  }
}

// Hides the series belonging to the nodes the filter is not showing. Series
// not named after a node, such as the per-verb or per-direction ones, are
// always kept. Returns nothing without a filter, so pages that have none keep
// whatever the user toggled in the legend.
function metricsLegendSelection(seriesNames) {
  const filter = $('#metrics-container #node-filter');
  if (!filter.length) {
    return undefined;
  }

  const node = filter.val() || 'all';
  const nodes = filter.find('option').map(function () { return this.value; }).get();
  const selected = {};
  for (const name of seriesNames) {
    const owner = nodes.find(value => value !== 'all' && (name === value || name.endsWith(' ' + value)));
    selected[name] = node === 'all' || !owner || owner === node;
  }
  return selected;
}

function queryAndUpdateChart(chartInstance, start_time, end_time) {
  const metricKey = chartInstance.key;
  const params = {
    key: metricKey,
    start: start_time.toISOString(),
    end: end_time.toISOString()
  }
  const queryString = new URLSearchParams(params).toString();
  const url = $("#metrics-container").data("metrics-url") + "/metrics?" + queryString;

  fetch(url, {headers: {'Accept': 'application/json'}})
    .then(response => {
      if (!response.ok) {
        throw new Error(`Response status: ${response.status}`);
      }

      return response.json();
    })
    .then(data => {
      const metrics = data.metrics || [];

      if (metrics.length === 0) {
        console.warn(`No metrics found for ${metricKey}`);
        return;
      }

      const metric = metrics[0];
      const chartSeries = [];

      for (const series of metric["series"]) {
        const values = series["values"];
        const seriesData = values.map(item => {
          const ts = item[0] * 1000;
          const value = Number(Number(item[1]).toFixed(2));
          return [ts, value]
        });
        const labels = series["labels"];
        const nameParts = Object.keys(labels)
          .filter(key => key !== "name" && key !== "__name__")
          .map(key => labels[key]);
        nameParts.unshift(labels["name"]);
        const seriesName = nameParts.filter(Boolean).join(" ") || metric["name"];

        chartSeries.push({
          name: seriesName,
          type: 'line',
          data: seriesData,
          symbol: 'circle',
          smooth: true,
          itemStyle: {
            opacity: 0,
          },
          emphasis: {
            itemStyle: {
              opacity: 1,
            },
          },
        });
      }

      const legend = {
        type: 'scroll',
        data: chartSeries.map(series => series.name),
        right: '2%',
        ...(darkTheme && {
          pageIconColor: cssVariable('--text-strong'),
          pageIconInactiveColor: cssVariable('--text-faint')
        })
      };
      const legendSelection = metricsLegendSelection(legend.data);
      if (legendSelection) {
        legend.selected = legendSelection;
      }

      chartInstance.chart.hideLoading();
      chartInstance.chart.setOption({
        ...chartInstance.chart.getOption(),
        legend,
        xAxis: {
          type: 'time',
          min: start_time.getTime(),
          max: end_time.getTime(),
          splitLine: { show: true },
          axisLabel: { hideOverlap: true }
        },
        series: chartSeries,
        graphic: [],
      }, true);
      if (chartInstance.zoomable) {
        // The fetched data now spans exactly the requested window, so undo
        // any client-side zoom clip left over from a brush selection.
        chartInstance.chart.dispatchAction({ type: 'dataZoom', start: 0, end: 100 });
        enableChartZoom(chartInstance);
      }
      chartInstance.chart.resize();
    })
    .catch(error => {
      chartInstance.chart.hideLoading();
      chartInstance.chart.setOption({
        graphic: {
          type: 'text',
          left: 'center',
          top: 'middle',
          style: {
            text: 'Failed to load data. Please refresh the charts to try again.',
            fontSize: 18,
            fill: darkTheme ? cssVariable('--danger') : '#c00'
          }
        }
      });

      console.error(`Error fetching data for ${metricKey}: ${error}`)
    });
}

function updateMetricsCharts() {
  let start_time, end_time;
  // A window (data-start, and data-end or now) bounds the charts to a job.
  const windowStart = $('#metrics-container').attr('data-start');
  if (metricsZoomRange) {
    start_time = metricsZoomRange.start;
    end_time = metricsZoomRange.end;
  } else if (windowStart) {
    const windowEnd = $('#metrics-container').attr('data-end');
    const timeRange = $('#metrics-container #time-range').val() || 'window';
    // The start is the server's time, so a browser clock that is behind can't
    // put the end before it.
    end_time = new Date(windowEnd || Math.max(Date.now(), new Date(windowStart).getTime()));
    if (timeRange === 'window') {
      start_time = new Date(windowStart);
    } else {
      start_time = new Date(end_time.getTime() - durationToSeconds(timeRange) * 1000);
    }
  } else {
    const timeDuration = $('#metrics-container #time-range').val() || "1h";
    const timeDurationSeconds = durationToSeconds(timeDuration);
    start_time = new Date(Date.now() - timeDurationSeconds * 1000);
    end_time = new Date(Date.now());
  }

  for (const chartInstance of metricsCharts) {
    chartInstance.chart.showLoading(darkTheme ? { maskColor: 'rgba(0, 0, 0, 0.4)', textColor: cssVariable('--text-strong') } : {});
    queryAndUpdateChart(chartInstance, start_time, end_time);
  }
}

function durationToSeconds(durationStr) {
  const units = {
    "s": 1,
    "m": 60,
    "h": 60 * 60,
    "d": 24 * 60 * 60,
  };
  const count = parseInt(durationStr.slice(0, -1));
  const unit = durationStr.slice(-1);
  if (isNaN(count) || !units[unit]) {
    throw new Error("Invalid duration format");
  }
  return count * units[unit];
}

function bytesFormatter(unit, precision) {
  const unitParts = unit.split('/');
  const suffix = unitParts.length > 1 ? "/" + unitParts[1] : "";

  return function (value, index) {
    if (value >= 1024 ** 4) return flexiblePrecision(value / (1024 ** 4), precision) + ' TiB' + suffix;
    if (value >= 1024 ** 3) return flexiblePrecision(value / (1024 ** 3), precision) + ' GiB' + suffix;
    if (value >= 1024 ** 2) return flexiblePrecision(value / (1024 ** 2), precision) + ' MiB' + suffix;
    if (value >= 1024) return flexiblePrecision(value / 1024, precision) + ' KiB' + suffix;
    return value + ' bytes' + suffix;
  }
}

function opsFormatter(unit, precision) {
  const unitParts = unit.split('/');
  const suffix = unitParts.length > 1 ? "/" + unitParts[1] : "";
  const unitName = unitParts[0];

  return function (value, index) {
    if (value >= 1000 ** 3) return flexiblePrecision(value / (1000 ** 3), precision) + ' G ' + unitName + suffix;
    if (value >= 1000 ** 2) return flexiblePrecision(value / (1000 ** 2), precision) + ' M ' + unitName + suffix;
    if (value >= 1000) return flexiblePrecision(value / 1000, precision) + ' K ' + unitName + suffix;
    return value + ' ' + unitName + suffix;
  }
}

function unitFormatter(unit, precision = 0) {
  if (unit.startsWith("bytes")) {
    return bytesFormatter(unit, precision);
  } else if (unit == "IOPS" || unit.startsWith("ops") || unit.startsWith("count") || unit.startsWith("deadlock")) {
    return opsFormatter(unit, precision);
  } else {
    return function (value, index) {
      return value + ' ' + unit;
    }
  }
}

function toLocalISOString(date) {
  const pad = n => String(n).padStart(2, '0');
  const tz = -date.getTimezoneOffset();
  const sign = tz >= 0 ? '+' : '-';
  const tzH = pad(Math.floor(Math.abs(tz) / 60));
  const tzM = pad(Math.abs(tz) % 60);
  return (
    date.getFullYear() + '-' +
    pad(date.getMonth() + 1) + '-' +
    pad(date.getDate()) + 'T' +
    pad(date.getHours()) + ':' +
    pad(date.getMinutes()) + ':' +
    pad(date.getSeconds())
  );
}

function debounce(callback, delay = 1000) {
  let timeout;
  return (...args) => {
    clearTimeout(timeout);
    timeout = setTimeout(() => {
      callback(...args);
    }, delay);
  };
}

// Increase precision for values less than 10 if using 0 precision, to not
// repeat the same single-digit axis value multiple times.
function flexiblePrecision(value, precision) {
  const increasedPrecision = Math.max(1, precision);

  return (value < 10) ? value.toFixed(increasedPrecision) : value.toFixed(precision);
}

function addRowToConfigCard(card, key, value) {
  const placeholder = card.find(".config-placeholder-group");
  if (!placeholder.length) return;
  const newRow = placeholder.clone(true);
  newRow.data("config-id", (placeholder.data("config-id") || 0) + 1);
  newRow.find("input").prop("disabled", false);
  newRow.find("input").eq(0).val(key);
  newRow.find("input").eq(1).val(value);
  newRow.removeClass("config-placeholder-group").addClass("config-group").prop("hidden", false);
  placeholder.before(newRow);
}

function setupPgConfigCard() {
  $(".delete-config-btn").on("click", function (event) {
    const configGroup = $(this).closest(".config-row");
    configGroup.remove();
  });

  $(".add-config-btn").on("click", function (e) {
    e.preventDefault();
    const createConfigGroup = $(e.target).closest(".config-row");
    const keyInput = createConfigGroup.find("input").eq(0);
    const valueInput = createConfigGroup.find("input").eq(1);
    if (!keyInput[0].reportValidity()) return;
    addRowToConfigCard(createConfigGroup.parent(), keyInput.val(), valueInput.val());
    keyInput.val("");
    valueInput.val("");
  });
}

function setupStructuredDataCard() {
  function addKvRow(addBtn) {
    const newKvRow = $(addBtn).closest(".new-sd-kv-row");
    const group = $(addBtn).closest(".sd-id-group");
    const sdId = group.data("sd-id");
    const keyInput = newKvRow.find(".new-sd-key");
    const valueInput = newKvRow.find(".new-sd-value");
    const key = keyInput.val().trim();
    if (!key) return;

    const placeholder = group.find(".sd-kv-placeholder-row");
    const newRow = placeholder.clone(true);
    newRow.find('input[name="structured_data_ids[]"]').val(sdId).prop("disabled", false);
    newRow.find('input[name="structured_data_keys[]"]').val(key).prop("disabled", false);
    newRow.find('input[name="structured_data_values[]"]').val(valueInput.val()).prop("disabled", false);
    newRow.removeClass("sd-kv-placeholder-row").addClass("sd-kv-row").prop("hidden", false);

    group.find(".sd-kv-rows").append(newRow);
    keyInput.val("");
    valueInput.val("");
  }

  $(document).on("click", ".add-sd-id-btn", function (e) {
    e.preventDefault();
    const nameInput = $(this).siblings(".new-sd-id-name");
    const sdId = nameInput.val().trim();
    if (!sdId) return;

    const placeholder = $(".sd-id-placeholder-group");
    const newGroup = placeholder.clone(true);
    newGroup.attr("data-sd-id", sdId);
    newGroup.find(".sd-id-label").text(sdId);
    newGroup.removeClass("sd-id-placeholder-group").addClass("sd-id-group").prop("hidden", false);

    placeholder.before(newGroup);
    nameInput.val("");
  });

  $(document).on("click", ".add-sd-kv-btn", function (e) {
    e.preventDefault();
    addKvRow(this);
  });

  $(document).on("click", ".delete-sd-id-btn", function (e) {
    e.preventDefault();
    $(this).closest(".sd-id-group").remove();
  });

  $(document).on("click", ".delete-sd-kv-btn", function (e) {
    e.preventDefault();
    $(this).closest(".sd-kv-row").remove();
  });

  $(document).on("submit", "form:has(#sd-id-groups)", function () {
    $(".sd-id-group .add-sd-kv-btn").each(function () {
      addKvRow(this);
    });
  });
}

function setupLogDestinationForm() {
  function protocolFor(type) {
    return type === "otlp" ? "https://" : "tcp://";
  }

  function stripProtocol(url) {
    return url.replace(/^https?:\/\/|^tcp:\/\//, "");
  }

  $(document).on("change", "#log-destination-provider", function () {
    const selected = $(this).find("option:selected");
    const type = selected.data("type");
    const url = selected.data("url") || "";
    const headers = selected.data("headers") || [];

    $("#log-destination-type").val(type);
    $("#url-prefix").text(protocolFor(type));
    $("#url-display").val(url ? stripProtocol(url) : "");
    $("label[for='url-display']").text(type === "otlp" ? "OTLP Endpoint URL" : "Syslog TCP Endpoint");

    if (type === "otlp") {
      $("#log-destination-otlp-auth").prop("hidden", false);
      $("#log-destination-syslog-auth").prop("hidden", true);
      const card = $("#log-destination-otlp-auth");
      card.find(".config-group").remove();
      headers.forEach(([key, value]) => addRowToConfigCard(card, key, value));
    } else {
      $("#log-destination-otlp-auth").prop("hidden", true);
      $("#log-destination-syslog-auth").prop("hidden", false);
    }
  });
}

// Multi-value input: a data-multi-input container holds .multi-input-row rows;
// Add clones the last row, Remove always keeps one.
$(document).on("click", ".add-multi-input", function (event) {
  event.preventDefault();
  const container = $($(this).data("target"));
  const row = container.find(".multi-input-row").last().clone();
  row.find("input, select").val("").removeAttr("id");
  container.append(row);
});

$(document).on("click", ".remove-multi-input", function (event) {
  event.preventDefault();
  const container = $(this).closest("[data-multi-input]");
  const row = $(this).closest(".multi-input-row");
  if (container.find(".multi-input-row").length > 1) {
    row.remove();
  } else {
    row.find("input, select").val("");
  }
});

function updateBackupMaintenanceWarning() {
  const form = $("#backup-schedule-form");
  const overlaps = form.data("backup-overlaps");
  if (!overlaps) return;
  const start = form.find("#backup_window_start_at").val();
  const period = form.find("#backup_period_hours").val();
  const overlapping = start !== "" && (overlaps[period] || []).includes(parseInt(start, 10));
  $("#backup-maintenance-warning").prop("hidden", !overlapping);
}

$(document).on("change", "#backup-schedule-form select", updateBackupMaintenanceWarning);
$(updateBackupMaintenanceWarning);
