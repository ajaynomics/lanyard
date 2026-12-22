// passbolt-save saves one new sign-in to Passbolt, as `passbolt create
// resource` does, but reads it from standard input: go-passbolt-cli (0.5.3)
// takes a password only as an argument, and every local account can read a
// process's arguments. One JSON object in, {"name","uri","username",
// "password","account","answers"}; the server, key and passphrase from the environment, as the
// CLI reads them, and the hosts inside it may reach in INTERNAL_HOSTS
// (vaultdial); {"id": "..."} out. lib/durable_assistants/passbolt.rb runs it.
//
// `passbolt-save fill` fills an existing, empty entry instead (SignInLink):
// {"id","username","password","account","answers"} in, the same {"id"} out.
// It refuses an entry that already has a password, so nothing is ever
// overwritten.
//
// `passbolt-save update` updates an existing entry in place (the signed-in
// person's own form submit in Conversations::Invocations::SignInsController),
// keeping its existing sharing and permissions.
//
// "answers" are security questions, each {"question","answer"}, kept as
// Passbolt keeps them: custom fields of a v5 entry, the question in its
// metadata and the answer in its secret (DurableAssistants::Passbolt.answers_in).
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"regexp"
	"strings"
	"time"

	"github.com/ajaynomics/durable-assistants/passbolt-save/vaultdial"
	"github.com/google/uuid"
	"github.com/passbolt/go-passbolt/api"
	"github.com/passbolt/go-passbolt/helper"
)

func main() {
	run := save
	if len(os.Args) > 1 {
		switch os.Args[1] {
		case "fill":
			run = fill
		case "update":
			run = update
		default:
			fmt.Fprintf(os.Stderr, "passbolt-save: unknown mode %q\n", os.Args[1])
			os.Exit(1)
		}
	}
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, "passbolt-save:", err)
		os.Exit(1)
	}
}

// A security question and its answer.
type answer struct{ Question, Answer string }

func save() error {
	var entry struct {
		Name, URI, Username, Password, Account string
		Answers                                []answer
	}
	if err := json.NewDecoder(os.Stdin).Decode(&entry); err != nil {
		return fmt.Errorf("reading the sign-in: %w", err)
	}
	if entry.Name == "" || entry.Password == "" {
		return fmt.Errorf("a sign-in needs a name and a password")
	}
	if err := checkLines(entry.Account, entry.Answers); err != nil {
		return err
	}

	return withClient(func(ctx context.Context, client *api.Client) (string, error) {
		description := ""
		if entry.Account != "" {
			description = withAccount("", entry.Account)
		}
		if len(entry.Answers) == 0 {
			return helper.CreateResource(ctx, client, "", entry.Name, entry.Username, entry.URI, entry.Password, description)
		}
		if client.MetadataTypeSettings().DefaultResourceType != api.PassboltAPIVersionTypeV5 {
			return "", errors.New("this password manager makes entries that can't hold security questions")
		}
		metadata := map[string]any{"name": entry.Name, "username": entry.Username, "uris": []string{entry.URI}}
		secret := map[string]any{"password": entry.Password, "description": description}
		withAnswers(metadata, secret, entry.Answers)
		return helper.CreateResourceGeneric(ctx, client, "v5-default", "", metadata, secret)
	})
}

func fill() error {
	return writeExisting(false)
}

func update() error {
	return writeExisting(true)
}

func writeExisting(allowOverwrite bool) error {
	var entry struct {
		ID, Username, Password, Account string
		Answers                         []answer
	}
	if err := json.NewDecoder(os.Stdin).Decode(&entry); err != nil {
		return fmt.Errorf("reading the sign-in: %w", err)
	}
	if entry.ID == "" || entry.Password == "" {
		return fmt.Errorf("a fill needs an entry and a password")
	}
	if err := checkLines(entry.Account, entry.Answers); err != nil {
		return err
	}

	return withClient(func(ctx context.Context, client *api.Client) (string, error) {
		return entry.ID, fillEntry(ctx, client, entry.ID, entry.Username, entry.Password, entry.Account, entry.Answers, allowOverwrite)
	})
}

// An account and each question and answer are one line, and every
// question has its answer.
func checkLines(account string, answers []answer) error {
	if strings.ContainsAny(account, "\r\n") {
		return fmt.Errorf("an account is one line")
	}
	for _, a := range answers {
		if a.Question == "" || a.Answer == "" || strings.ContainsAny(a.Question+a.Answer, "\r\n") {
			return fmt.Errorf("a security question and its answer are each one line")
		}
	}
	return nil
}

// Adds each answer to the entry's custom fields, after any it has: the
// question in its metadata, the answer hidden in its secret, matched by a
// new id, as Passbolt's own extension saves them.
func withAnswers(metadata, secret map[string]any, answers []answer) {
	questions, _ := metadata["custom_fields"].([]any)
	values, _ := secret["custom_fields"].([]any)
	for _, a := range answers {
		id := uuid.NewString()
		questions = append(questions, map[string]any{"id": id, "type": "password", "metadata_key": a.Question})
		values = append(values, map[string]any{"id": id, "type": "password", "secret_value": a.Answer})
	}
	metadata["custom_fields"] = questions
	secret["custom_fields"] = values
}

// fillEntry writes the sign-in into an existing entry. go-passbolt's
// UpdateResource keeps every field it is not given and encrypts the secret
// again for each user the entry is shared with, so they all can read it.
// When allowOverwrite is false (`fill`), an entry that already has a password
// is refused; when true (`update`), the password is replaced in place.
func fillEntry(ctx context.Context, client *api.Client, id, username, password, account string, answers []answer, allowOverwrite bool) error {
	resource, err := client.GetResource(ctx, id)
	if err != nil {
		return fmt.Errorf("getting the entry: %w", err)
	}
	resourceType, err := client.GetResourceType(ctx, resource.ResourceTypeID)
	if err != nil {
		return fmt.Errorf("getting the entry's type: %w", err)
	}
	_, _, _, _, current, description, err := helper.GetResource(ctx, client, id)
	if err != nil {
		return err
	}
	if !allowOverwrite && current != "" {
		return errors.New("the entry already has a password, and it is never overwritten")
	}
	if account != "" {
		// A v4 entry whose type keeps the description outside its secret
		// stores it in the clear; an account goes only where it is encrypted.
		if resource.Metadata == "" && !resourceType.HasSecretField("description") {
			return errors.New("this entry's description is not encrypted, so it can't hold an account")
		}
		description = withAccount(description, account)
	}
	if len(answers) == 0 {
		return helper.UpdateResource(ctx, client, id, "", username, "", password, description)
	}
	if resource.Metadata == "" {
		return errors.New("this entry is an older kind that can't hold security questions")
	}
	secret, err := client.GetSecret(ctx, id)
	if err != nil {
		return fmt.Errorf("getting the entry's secret: %w", err)
	}
	_, metadata, secretFields, err := helper.GetResourceFieldMaps(client, *resource, *secret, *resourceType, true)
	if err != nil {
		return err
	}
	// Only what changes, with the custom fields it had and the new ones.
	metadataUpdates := map[string]any{"custom_fields": metadata["custom_fields"]}
	secretUpdates := map[string]any{"custom_fields": secretFields["custom_fields"], "password": password}
	if username != "" {
		metadataUpdates["username"] = username
	}
	if description != "" {
		metadataUpdates["description"] = description
	}
	withAnswers(metadataUpdates, secretUpdates, answers)
	return helper.UpdateResourceGeneric(ctx, client, id, metadataUpdates, secretUpdates)
}

var accountLine = regexp.MustCompile(`(?im)^[ \t]*account[ \t]*:[^\r\n]*`)

// The description with its first "Account: ..." line, the one the app reads
// (DurableAssistants::Passbolt.account_in), set to this account, or one put
// first when it has none. Every other line stays as it was.
func withAccount(description, account string) string {
	line := "Account: " + account
	if location := accountLine.FindStringIndex(description); location != nil {
		return description[:location[0]] + line + description[location[1]:]
	}
	if description == "" {
		return line
	}
	return line + "\n" + description
}

func withClient(work func(context.Context, *api.Client) (string, error)) error {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	// Each connection, a redirect's too, is refused if it lands inside
	// unless Rails lists its host (INTERNAL_HOSTS).
	wire := &http.Client{Transport: vaultdial.Transport(os.Getenv("INTERNAL_HOSTS"))}
	client, err := api.NewClient(wire, "", os.Getenv("SERVERADDRESS"), os.Getenv("USERPRIVATEKEY"), os.Getenv("USERPASSWORD"))
	if err != nil {
		return err
	}
	if err := client.Login(ctx); err != nil {
		return err
	}
	id, err := work(ctx, client)
	// The entry is saved or not by now; a failed logout only leaves a
	// session to expire, so it must not report a saved entry as unsaved.
	if logoutErr := client.Logout(ctx); logoutErr != nil {
		fmt.Fprintln(os.Stderr, "passbolt-save: logout:", logoutErr)
	}
	if err != nil {
		return err
	}
	return json.NewEncoder(os.Stdout).Encode(map[string]string{"id": id})
}
