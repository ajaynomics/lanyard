# The install's own pages, drawn by config/routes.rb. Its Terms and Privacy, open to anyone where APP__LEGAL_DIR holds them.
get "terms", to: "legal_pages#terms", as: :terms
get "terms/fr", to: "legal_pages#terms_fr", as: :terms_fr
get "privacy", to: "legal_pages#privacy", as: :privacy
# The texting box as the cell forms have it, for the carriers' 10DLC review, where the legal pages are on.
get "sms", to: "legal_pages#sms", as: :sms
