module Draft exposing (Model, Msg(..), init, update, view)

import Html exposing (..)
import Html.Attributes exposing (class, disabled, maxlength, placeholder, value)
import Html.Events exposing (onClick, onInput, onSubmit)
import Http
import Json.Decode as D
import Json.Encode as E


type alias Customer =
    { id : String, name : String, currency : String }


type alias Line =
    { description : String, amount : String }


type alias Model =
    { query : String
    , results : List Customer
    , cursor : Maybe String
    , selected : Maybe Customer
    , adding : Bool
    , name : String
    , vat : String
    , currency : String
    , lines : List Line
    , busy : Bool
    , error : String
    , key : String
    }


init : String -> Model
init key =
    { query = "", results = [], cursor = Nothing, selected = Nothing
    , adding = False, name = "", vat = "", currency = "EUR"
    , lines = [ Line "" "" ], busy = False, error = "", key = key
    }


type Msg
    = Cancel
    | Edit (Model -> Model)
    | Search (Maybe String)
    | Found (Result Http.Error ( List Customer, Maybe String ))
    | SaveCustomer
    | Saved (Result Http.Error String)
    | Create
    | Created (Result Http.Error String)


customer : D.Decoder Customer
customer =
    D.map3 Customer
        (D.field "customer_id" D.string)
        (D.at [ "name", "untrusted" ] D.string)
        (D.field "currency" D.string)


write : String -> String -> List ( String, E.Value ) -> String -> (Result Http.Error String -> Msg) -> Cmd Msg
write key op fields idField msg =
    Http.request
        { method = "POST"
        , headers = [ Http.header "Idempotency-Key" key ]
        , url = "/op/" ++ op
        , body = Http.jsonBody (E.object fields)
        , expect = Http.expectJson msg (D.at [ "data", idField ] D.string)
        , timeout = Just 15000
        , tracker = Nothing
        }


amount : Line -> Int
amount line =
    String.toInt line.amount |> Maybe.withDefault 0


valid : Line -> Bool
valid line =
    String.trim line.description /= "" && amount line > 0 && amount line <= 9007199254740991


encodeLine : Line -> E.Value
encodeLine line =
    E.object
        [ ( "description", E.string (String.trim line.description) )
        , ( "amount_cents", E.int (amount line) )
        ]


update : String -> Msg -> Model -> ( Model, Cmd Msg, Maybe String )
update nextKey msg m =
    let
        idle state =
            ( state, Cmd.none, Nothing )

        request command =
            ( { m | busy = True, error = "" }, command, Nothing )

        failure message =
            idle { m | busy = False, error = message }

        -- Change the key only when the payload changes. A retry after a timeout
        -- must replay the same operation, even if the first response was lost.
        changed state =
            idle { state | key = nextKey, error = "", busy = False }
    in
    case msg of
        Cancel ->
            idle (init nextKey)

        Edit change ->
            changed (change m)

        Search cursor ->
            let
                fields =
                    case cursor of
                        Nothing ->
                            []

                        Just after ->
                            [ ( "cursor", E.string after ) ]
            in
            request <|
                Http.post
                    { url = "/op/customer.search"
                    , body = Http.jsonBody (E.object (( "query", E.string (String.trim m.query) ) :: fields))
                    , expect = Http.expectJson Found (D.map2 Tuple.pair
                        (D.at [ "data", "items" ] (D.list customer))
                        (D.maybe (D.field "next_cursor" D.string)))
                    }

        Found (Ok ( matches, cursor )) ->
            idle { m | busy = False, results = matches, cursor = cursor
                 , error = if List.isEmpty matches then "No matches. Try another name or add a customer." else ""
                 }

        Found (Err _) ->
            failure "Could not search customers. Try again."

        SaveCustomer ->
            let
                extra =
                    if String.trim m.vat == "" then
                        []
                    else
                        [ ( "vat_code", E.string (String.trim m.vat) ) ]
            in
            request (write m.key "customer.create"
                (( "name", E.string (String.trim m.name) ) :: ( "currency", E.string m.currency ) :: extra)
                "customer_id" Saved)

        Saved (Ok id) ->
            changed { m | selected = Just (Customer id (String.trim m.name) m.currency)
                    , adding = False, results = [], cursor = Nothing, name = "", vat = "", query = "" }

        Saved (Err (Http.BadStatus 422)) ->
            failure "This VAT code is already registered. Search for the existing customer."

        Saved (Err _) ->
            failure "Customer save unconfirmed. Retry without editing to reuse the same request."

        Create ->
            case m.selected of
                Nothing ->
                    failure "Choose a customer first."

                Just c ->
                    request (write m.key "invoice.create"
                        [ ( "customer_id", E.string c.id )
                        , ( "currency", E.string c.currency )
                        , ( "lines", E.list encodeLine m.lines )
                        ] "invoice_id" Created)

        Created (Ok id) ->
            ( init nextKey, Cmd.none, Just id )

        Created (Err _) ->
            failure "Draft save unconfirmed. Retry without editing to reuse the same request."


field : String -> String -> String -> Int -> (String -> Model -> Model) -> Html Msg
field title hint current maxLength change =
    label []
        [ text title
        , input [ placeholder hint, value current, maxlength maxLength, onInput (Edit << change) ] []
        ]


newCustomer : Model -> Html Msg
newCustomer m =
    form [ onSubmit SaveCustomer ]
        [ div [ class "fields" ]
            [ field "Name" "Acme SRL" m.name 200 (\v s -> { s | name = v })
            , field "VAT code (optional)" "RO12345678" m.vat 100 (\v s -> { s | vat = v })
            , label []
                [ text "Currency"
                , select [ onInput (\v -> Edit (\s -> { s | currency = v })) ]
                    (List.map (\v -> option [ Html.Attributes.selected (v == m.currency) ] [ text v ]) [ "EUR", "RON", "USD" ])
                ]
            ]
        , p [] [ text "Saving adds this customer immediately, even if you cancel the invoice." ]
        , button [ class "primary", disabled (String.trim m.name == "") ] [ text "Save customer" ]
        ]


lineView : Bool -> Int -> Line -> Html Msg
lineView removable index line =
    let
        change edit v s =
            { s | lines = List.indexedMap (\i l -> if i == index then edit v l else l) s.lines }
    in
    div [ class "fields" ]
        [ field "Description" "Consulting services" line.description 500 (change (\v l -> { l | description = v }))
        , field "Amount (cents)" "15000" line.amount 16 (change (\v l -> { l | amount = v }))
        , if removable then
            button [ onClick (Edit (\s -> { s | lines = List.take index s.lines ++ List.drop (index + 1) s.lines })) ] [ text "Remove" ]
          else
            text ""
        ]


invoice : Model -> Html Msg
invoice m =
    let
        total =
            List.sum (List.map amount m.lines)

        ready =
            List.all valid m.lines && total <= 9007199254740991

        match c =
            button [ class "match", onClick (Edit (\s -> { s | selected = Just c, results = [], cursor = Nothing, query = "" })) ]
                [ text (c.name ++ " · " ++ c.currency ++ " · " ++ c.id) ]
    in
    div []
        [ div [ class "fields" ]
            [ form [ onSubmit (Search Nothing), class "fields" ]
                [ field "Customer" "Search by name or VAT code" m.query 200
                    (\v s -> { s | query = v, results = [], cursor = Nothing })
                , button [ class "primary", disabled (String.trim m.query == "") ] [ text "Find" ]
                ]
            , button [ onClick (Edit (\s -> { s | adding = True })) ] [ text "+ New customer" ]
            ]
        , div [] (List.map match m.results)
        , case m.cursor of
            Just cursor ->
                button [ onClick (Search (Just cursor)) ] [ text "More matches" ]
            Nothing ->
                text ""
        , case m.selected of
            Just c ->
                p [ class "chosen" ] [ text (c.name ++ " · " ++ c.currency ++ " · " ++ c.id) ]
            Nothing ->
                text ""
        , div [] (List.indexedMap (lineView (List.length m.lines > 1)) m.lines)
        , button [ disabled (List.length m.lines >= 100), onClick (Edit (\s -> { s | lines = s.lines ++ [ Line "" "" ] })) ] [ text "+ Add line" ]
        , footer []
            [ text (if ready then "Total " ++ String.fromInt total ++ " cents" else "Enter a description and positive whole cents for each line.")
            , button [ class "primary", disabled (not ready || m.selected == Nothing), onClick Create ] [ text "Create draft" ]
            ]
        ]


view : Msg -> Model -> Html Msg
view cancel m =
    fieldset [ disabled m.busy ]
        [ section []
            [ h2 [] [ text (if m.adding then "New customer" else "New invoice") ]
            , if m.adding then
                button [ onClick (Edit (\s -> { s | adding = False })) ] [ text "Back" ]
              else
                button [ onClick cancel ] [ text "Cancel" ]
            ]
        , if m.adding then newCustomer m else invoice m
        , div [ Html.Attributes.attribute "role" "alert" ] [ text m.error ]
        ]
