// Settings' own controllers, loaded with the pages that use them (layouts/settings,
// agents/new, agents/reporting/edit, usernames/edit) rather than with every page, so a thread's first load stays within
// its budget.
import { application } from "controllers/application"
import "keeps_typing"
import NotificationsController from "settings/notifications_controller"
import AddressPreviewController from "settings/address_preview_controller"
import AutosaveController from "settings/autosave_controller"
import ThinkingLevelsController from "settings/thinking_levels_controller"
import SearchListController from "settings/search_list_controller"
import SkillFolderController from "settings/skill_folder_controller"
import HandleController from "settings/handle_controller"
import OfferController from "settings/offer_controller"
import CredentialKindController from "settings/credential_kind_controller"
import ReportingPickerController from "settings/reporting_picker_controller"

application.register("notifications", NotificationsController)
application.register("address-preview", AddressPreviewController)
application.register("autosave", AutosaveController)
application.register("thinking-levels", ThinkingLevelsController)
application.register("search-list", SearchListController)
application.register("skill-folder", SkillFolderController)
application.register("handle", HandleController)
application.register("offer", OfferController)
application.register("credential-kind", CredentialKindController)
application.register("reporting-picker", ReportingPickerController)
