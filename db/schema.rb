# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2026_12_22_110000) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "dependency_branches", force: :cascade do |t|
    t.bigint "preview_id", null: false
    t.string "app_name", null: false
    t.string "branch", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["preview_id", "app_name"], name: "index_dependency_branches_on_preview_id_and_app_name", unique: true
  end

  create_table "events", force: :cascade do |t|
    t.string "action", null: false
    t.bigint "preview_id"
    t.string "app_name", null: false
    t.string "branch", null: false
    t.string "user_email"
    t.boolean "automatic", default: false, null: false
    t.datetime "created_at", null: false
    t.index ["created_at"], name: "index_events_on_created_at"
    t.index ["preview_id"], name: "index_events_on_preview_id"
  end

  create_table "previews", force: :cascade do |t|
    t.string "app_name", null: false
    t.string "branch", null: false
    t.string "slug", null: false
    t.string "status", default: "queued", null: false
    t.string "container_id"
    t.string "status_message"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "parent_id"
    t.string "public_hostname"
    t.datetime "last_interacted_at"
    t.boolean "full_stack", default: false, null: false
    t.string "env_digest"
    t.string "github_repo"
    t.integer "github_pr_number"
    t.bigint "github_deployment_id"
    t.index ["parent_id"], name: "index_previews_on_parent_id"
    t.index ["public_hostname"], name: "index_previews_on_public_hostname", unique: true
    t.index ["slug"], name: "index_previews_on_slug", unique: true
  end

  create_table "users", force: :cascade do |t|
    t.string "name", null: false
    t.string "uid", null: false
    t.string "email", null: false
    t.boolean "remotely_signed_out"
    t.text "permissions"
    t.string "organisation_slug"
    t.string "organisation_content_id"
    t.boolean "disabled", default: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["email"], name: "index_users_on_email", unique: true
    t.index ["uid"], name: "index_users_on_uid", unique: true
  end

  add_foreign_key "dependency_branches", "previews"
  add_foreign_key "previews", "previews", column: "parent_id"
end
