// Loaded on Settings (via settings.js) and on any thread showing a working helper's Message form,
// so a thread with no helper pays nothing on first load (FirstLoadBudgetTest).
import { application } from "controllers/application"
import KeepsTypingController from "settings/keeps_typing_controller"

application.register("keeps-typing", KeepsTypingController)
