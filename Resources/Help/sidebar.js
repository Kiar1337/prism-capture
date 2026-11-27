(function () {
    const sidebar = document.querySelector("nav.help-sidebar");
    if (!sidebar) return;

    function setSidebarVisible(visible) {
        sidebar.setAttribute("aria-hidden", visible ? "false" : "true");
        document.body.classList.toggle("sidebar-hidden", !visible);
        if (window.HelpViewer && typeof window.HelpViewer.setTOCButton === "function") {
            window.HelpViewer.setTOCButton(visible);
        }
    }

    if (window.HelpViewer && typeof window.HelpViewer.showTOCButton === "function") {
        window.setTimeout(function () {
            window.HelpViewer.showTOCButton(
                true,
                function () { setSidebarVisible(true); },
                function () { setSidebarVisible(false); }
            );
            setSidebarVisible(true);
        }, 80);
    }
})();
