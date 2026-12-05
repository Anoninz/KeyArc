const storageKey = "keyarc-language";
const buttons = [...document.querySelectorAll("[data-language]")];
const translations = [...document.querySelectorAll("[data-zh], [data-zh-label]")].map((element) => {
  const attribute = element.hasAttribute("data-zh-label") ? "aria-label"
    : element instanceof HTMLMetaElement ? "content" : null;
  return {
    element, attribute,
    english: attribute ? element.getAttribute(attribute) : element.textContent,
    chinese: element.dataset.zhLabel ?? element.dataset.zh,
    lang: element.lang,
  };
});

function supported(language) {
  return language === "en" || language === "zh" ? language : null;
}

function savedLanguage() {
  try {
    return supported(localStorage.getItem(storageKey));
  } catch {
    return null;
  }
}

function showLanguage(language) {
  const chinese = language === "zh";
  document.documentElement.lang = chinese ? "zh-Hans" : "en";
  for (const { element, attribute, english, chinese: translation, lang } of translations) {
    const text = chinese ? translation : english;
    if (attribute) element.setAttribute(attribute, text);
    else element.textContent = text;
    if (element.dataset.zhLang) element.lang = chinese ? element.dataset.zhLang : lang;
  }
  for (const button of buttons) {
    button.setAttribute("aria-pressed", String(button.dataset.language === language));
  }
}

const url = new URL(location.href);
const preferred = (navigator.languages?.[0] ?? navigator.language ?? "").toLowerCase();
showLanguage(supported(url.searchParams.get("lang")) ?? savedLanguage() ?? (preferred.startsWith("zh") ? "zh" : "en"));

for (const button of buttons) {
  button.addEventListener("click", () => {
    const language = button.dataset.language;
    showLanguage(language);
    try {
      localStorage.setItem(storageKey, language);
    } catch {
      // Switching still works when storage is unavailable.
    }
    if (location.protocol !== "file:") {
      const current = new URL(location.href);
      current.searchParams.set("lang", language);
      history.replaceState(null, "", current);
    }
  });
}
