/* Interactive Command Builder & Clipboard Helpers for Sealock Landing Page */

(() => {
  const AGENT_HOSTS = {
    claude: ["api.anthropic.com", "claude.ai"],
    codex: ["api.openai.com", "chatgpt.com"],
    gemini: ["generativelanguage.googleapis.com", "cloudcode-pa.googleapis.com"],
    antigravity: ["cloudcode-pa.googleapis.com", "generativelanguage.googleapis.com"],
    opencode: ["opencode.ai", "models.dev", "+ active provider"],
    aider: ["active provider API only"],
  };

  const PRESET_HOSTS = {
    maven: ["repo1.maven.org", "repo.maven.apache.org"],
    gradle: ["services.gradle.org", "plugins.gradle.org", "@maven"],
    hexpm: ["hex.pm", "repo.hex.pm", "builds.hex.pm"],
    npm: ["registry.npmjs.org", "registry.yarnpkg.com"],
    cargo: ["crates.io", "index.crates.io", "static.crates.io"],
    pypi: ["pypi.org", "files.pythonhosted.org"],
    go: ["proxy.golang.org", "sum.golang.org"],
    github: ["github.com", "api.github.com", "raw.githubusercontent.com"],
  };

  const state = {
    agent: "claude",
    toolchains: new Set(["java"]),
    presets: new Set(["maven"]),
    herdr: true,
    readonly: false,
    hostAuth: false,
    offline: false,
    logEgress: false,
  };

  function sortedToolchains() {
    return Array.from(state.toolchains).sort();
  }

  const cmdEl = document.getElementById("builder-cmd");
  const outAgent = document.getElementById("sum-agent");
  const outNet = document.getElementById("sum-net");
  const outAuth = document.getElementById("sum-auth");
  const outFs = document.getElementById("sum-fs");
  const outMux = document.getElementById("sum-mux");
  const copyBuilderBtn = document.getElementById("copy-builder-btn");

  function buildCommand() {
    const parts = ["sealock"];

    if (state.agent !== "claude") {
      parts.push("-a", state.agent);
    }
    const toolchains = sortedToolchains();
    if (toolchains.length > 0) {
      parts.push("-t", toolchains.join(","));
    }
    if (state.herdr) {
      parts.push("--herdr");
    }
    if (state.readonly) {
      parts.push("-r");
    }
    if (state.hostAuth) {
      parts.push("--auth", "host");
    }
    if (state.offline) {
      parts.push("--net", "none");
    } else {
      if (state.presets.size > 0) {
        parts.push("--allow", Array.from(state.presets).join(","));
      }
      if (state.logEgress) {
        parts.push("--log-egress");
      }
    }

    return parts.join(" ");
  }

  function render() {
    if (!cmdEl) return;

    const cmd = buildCommand();
    cmdEl.textContent = cmd;

    // Update active pill states
    document.querySelectorAll("[data-agent]").forEach((btn) => {
      btn.classList.toggle("active", btn.dataset.agent === state.agent);
    });
    const toolchains = sortedToolchains();
    document.querySelectorAll("[data-toolchain]").forEach((btn) => {
      const tc = btn.dataset.toolchain;
      btn.classList.toggle(
        "active",
        tc === "base" ? toolchains.length === 0 : state.toolchains.has(tc)
      );
    });
    document.querySelectorAll("[data-preset]").forEach((btn) => {
      btn.classList.toggle("active", !state.offline && state.presets.has(btn.dataset.preset));
      btn.disabled = state.offline;
    });
    document.querySelectorAll("[data-toggle]").forEach((btn) => {
      const key = btn.dataset.toggle;
      btn.classList.toggle("active", Boolean(state[key]));
      if (key === "logEgress") {
        btn.disabled = state.offline;
      }
    });

    // Update live security summary
    outAgent.textContent =
      toolchains.length === 0
        ? `sealock-${state.agent}`
        : `sealock-${state.agent}-${toolchains.join("-")}`;

    if (state.offline) {
      outNet.textContent = "none (0 outbound hosts)";
      outNet.style.color = "var(--emerald)";
    } else {
      const hosts = [...AGENT_HOSTS[state.agent]];
      for (const p of state.presets) {
        hosts.push(...(PRESET_HOSTS[p] || []));
      }
      const preview = hosts.slice(0, 3).join(", ");
      const extra = hosts.length > 3 ? ` +${hosts.length - 3} more` : "";
      outNet.textContent = `restricted (${preview}${extra})`;
      outNet.style.color = "var(--cyan)";
    }

    outAuth.textContent = state.hostAuth
      ? "host (allowlisted 0600 temp copies)"
      : "env (API key vars only, no host files)";

    outFs.textContent = state.readonly
      ? "/app mounted read-only (:ro)"
      : "/app mounted read-write + secret scan";

    outMux.textContent = state.herdr
      ? "Herdr workspace (pane 1 auto-starts agent)"
      : "Direct single-agent TTY";
  }

  document.querySelectorAll("[data-agent]").forEach((btn) => {
    btn.addEventListener("click", () => {
      state.agent = btn.dataset.agent;
      render();
    });
  });

  document.querySelectorAll("[data-toolchain]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const tc = btn.dataset.toolchain;
      if (tc === "base") {
        state.toolchains.clear();
      } else if (state.toolchains.has(tc)) {
        state.toolchains.delete(tc);
      } else {
        state.toolchains.add(tc);
      }
      render();
    });
  });

  document.querySelectorAll("[data-preset]").forEach((btn) => {
    btn.addEventListener("click", () => {
      if (state.offline) return;
      const p = btn.dataset.preset;
      if (state.presets.has(p)) {
        state.presets.delete(p);
      } else {
        state.presets.add(p);
      }
      render();
    });
  });

  document.querySelectorAll("[data-toggle]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const key = btn.dataset.toggle;
      state[key] = !state[key];
      render();
    });
  });

  async function copyText(text, buttonEl) {
    try {
      await navigator.clipboard.writeText(text);
    } catch {
      const ta = document.createElement("textarea");
      ta.value = text;
      ta.style.position = "fixed";
      ta.style.opacity = "0";
      document.body.appendChild(ta);
      ta.select();
      document.execCommand("copy");
      document.body.removeChild(ta);
    }
    const orig = buttonEl.textContent;
    buttonEl.textContent = "Copied!";
    setTimeout(() => {
      buttonEl.textContent = orig;
    }, 1500);
  }

  if (copyBuilderBtn) {
    copyBuilderBtn.addEventListener("click", () => {
      copyText(buildCommand(), copyBuilderBtn);
    });
  }

  document.querySelectorAll("[data-copy]").forEach((btn) => {
    btn.addEventListener("click", () => {
      copyText(btn.dataset.copy, btn);
    });
  });

  // Mobile navigation drawer
  const navHeader = document.querySelector("header.nav");
  const navToggle = document.getElementById("nav-toggle");
  const mobileNav = document.getElementById("mobile-nav");

  if (navToggle && mobileNav) {
    const setNavOpen = (open) => {
      navToggle.setAttribute("aria-expanded", String(open));
      mobileNav.hidden = !open;
    };

    navToggle.addEventListener("click", () => {
      const isOpen = navToggle.getAttribute("aria-expanded") === "true";
      setNavOpen(!isOpen);
    });

    mobileNav.querySelectorAll("a").forEach((link) => {
      link.addEventListener("click", () => setNavOpen(false));
    });

    document.addEventListener("keydown", (event) => {
      if (event.key === "Escape" && navToggle.getAttribute("aria-expanded") === "true") {
        setNavOpen(false);
        navToggle.focus();
      }
    });

    document.addEventListener("click", (event) => {
      if (
        navToggle.getAttribute("aria-expanded") === "true" &&
        navHeader &&
        !navHeader.contains(event.target)
      ) {
        setNavOpen(false);
      }
    });

    const desktopMq = window.matchMedia("(min-width: 981px)");
    const handleDesktopChange = (event) => {
      if (event.matches) setNavOpen(false);
    };
    if (desktopMq.addEventListener) {
      desktopMq.addEventListener("change", handleDesktopChange);
    } else if (desktopMq.addListener) {
      desktopMq.addListener(handleDesktopChange);
    }
  }

  // Terminal recordings autoplay muted; visitors who prefer reduced motion
  // get the poster frame with playback controls instead.
  const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)");
  if (reducedMotion.matches) {
    document.querySelectorAll("video.terminal-video").forEach((video) => {
      video.removeAttribute("autoplay");
      video.pause();
      video.controls = true;
    });
  }

  render();
})();
