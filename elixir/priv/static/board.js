// Drag-and-drop support for the Kanban board LiveView.
// Registered as a LiveView hook through window.SymphonyHooks in the root layout.
(function () {
  window.SymphonyHooks = window.SymphonyHooks || {};

  function clearDropTargets(root) {
    root.querySelectorAll(".kanban-column.drop-target").forEach(function (column) {
      column.classList.remove("drop-target");
    });
  }

  window.SymphonyHooks.KanbanBoard = {
    mounted() {
      var hook = this;

      this.el.addEventListener("dragstart", function (event) {
        var card = event.target.closest("[data-issue-id]");
        if (!card) return;
        event.dataTransfer.setData("text/plain", card.dataset.issueId);
        event.dataTransfer.effectAllowed = "move";
        card.classList.add("dragging");
      });

      this.el.addEventListener("dragend", function (event) {
        var card = event.target.closest("[data-issue-id]");
        if (card) card.classList.remove("dragging");
        clearDropTargets(hook.el);
      });

      this.el.addEventListener("dragover", function (event) {
        var column = event.target.closest("[data-column-state]");
        if (!column) return;
        event.preventDefault();
        event.dataTransfer.dropEffect = "move";
        clearDropTargets(hook.el);
        column.classList.add("drop-target");
      });

      this.el.addEventListener("dragleave", function (event) {
        var column = event.target.closest("[data-column-state]");
        if (column && !column.contains(event.relatedTarget)) {
          column.classList.remove("drop-target");
        }
      });

      this.el.addEventListener("drop", function (event) {
        var column = event.target.closest("[data-column-state]");
        if (!column) return;
        event.preventDefault();
        var issueId = event.dataTransfer.getData("text/plain");
        clearDropTargets(hook.el);
        if (issueId) {
          hook.pushEvent("move_issue", {id: issueId, state: column.dataset.columnState});
        }
      });
    },
  };
})();
